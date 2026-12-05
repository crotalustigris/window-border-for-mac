// window-border — draw a colored outline around every on-screen window,
// one stable color per app, so you can tell windows apart at a glance.
//
// Reads only window geometry + owner app via CGWindowList (no screen-recording
// permission needed), and overlays a transparent, click-through border window
// ordered just above each target window so the layering stays correct.

#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ServiceManagement/ServiceManagement.h>

// ---- Tunables ----
// Settings marked [setting] are defaults. Override one on the command line for
// a single run, or save it with `defaults write` (also used at login), e.g.:
//   open WindowBorder.app --args -thickness 0.8 -rate 4
//   defaults write local.windowborder thickness -float 0.8
// Out-of-range values are ignored (logged) and the default is used.
//
// [setting] rate: how often to check window positions, in checks per second.
// Lower uses less CPU, but borders lag behind moved/resized/clicked windows by
// up to 1/rate seconds.
static const double kRateDefault = 5.0, kRateMin = 0.2, kRateMax = 60.0;
// [setting] thickness: border thickness as a percent of the screen the window
// is on: left/right edges use the screen width, top/bottom the screen height.
static const double kThicknessDefault = 0.5, kThicknessMax = 5.0;
// [setting] minWidth / minHeight: windows smaller than this (points) get no border.
static const double kMinWidthDefault = 80.0, kMinHeightDefault = 60.0;
// [setting] skipApps: extra app names to never outline (added to the built-in
// list below), e.g.  -skipApps '("Finder", "Notes")'
//                    defaults write local.windowborder skipApps -array Finder Notes
static const CGFloat kMinEdge = 1.0;      // never thinner than 1 pt
static const CGFloat kCornerRadius = 10.0;
// Colors for apps not pinned in colors.json. "Any shade" picks, from a hash of
// the app name, a point on the OKLCH color wheel, which is built so that equal
// steps look like equal changes to the eye (unlike HSB, where green fills a
// third of the wheel). The hash picks a hue angle anywhere around the wheel,
// one of the chroma levels (vivid edge → paler toward the middle) and one of
// the lightness levels, so apps with similar hues usually still look different.
// Colors too vivid for the screen are pulled toward the middle until they fit.
// Off uses the 12-color palette.
// This is the starting value; the "Use Any Shade" menu item changes and saves it.
static const BOOL kAnyShadeDefault = YES;
static const double kShadeChromas[] = { 0.17, 0.11, 0.06 };   // OKLCH C, 0..~0.37
static const double kShadeLightnesses[] = { 0.80, 0.62 };     // OKLCH L, 0..1

// Per-space colors (only with "Use Any Shade"). Only one space is on screen at
// a time, so colors only need to differ among the apps in the same space. When
// an app first appears in a space it gets the candidate color farthest (to the
// eye) from the colors already in use there, preferring its usual hash color
// on ties; it keeps that color in that space while this app is running.
// Candidates: every kSpaceHueStep degrees × each chroma × each lightness above.
// The "Separate Colors per Space" menu item changes and saves this setting.
static const BOOL kPerSpaceDefault = YES;
static const int kSpaceHueStep = 10;

static NSString *const kAnyShadePrefKey = @"anyShade";
static NSString *const kPerSpacePrefKey = @"perSpace";

// Private (but long-stable) CoreGraphics calls to get the active space's ID;
// there's no public API for it. Used the same way by yabai, Hammerspoon, etc.
typedef int CGSConnectionID;
extern CGSConnectionID CGSMainConnectionID(void);
extern uint64_t CGSGetActiveSpace(CGSConnectionID cid);

#pragma mark - OKLCH color

// OKLCH (lightness, chroma, hue°) → linear sRGB, via OKLab (Björn Ottosson).
static void OklchToLinearSRGB(double L, double C, double hueDeg, double rgb[3]) {
    double hr = hueDeg * M_PI / 180.0;
    double a = C * cos(hr), b = C * sin(hr);
    double l_ = L + 0.3963377774 * a + 0.2158037573 * b;
    double m_ = L - 0.1055613458 * a - 0.0638541728 * b;
    double s_ = L - 0.0894841775 * a - 1.2914855480 * b;
    double l = l_ * l_ * l_, m = m_ * m_ * m_, s = s_ * s_ * s_;
    rgb[0] =  4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s;
    rgb[1] = -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s;
    rgb[2] = -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s;
}

static BOOL InGamut(const double rgb[3]) {
    for (int i = 0; i < 3; i++) if (rgb[i] < -1e-4 || rgb[i] > 1.0 + 1e-4) return NO;
    return YES;
}

static double SRGBEncode(double x) {
    x = x < 0 ? 0 : (x > 1 ? 1 : x);
    return x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1.0 / 2.4) - 0.055;
}

// The chroma actually used for an OKLCH point: if it's more vivid than the
// screen can show, lower the chroma (keeping hue and lightness) until it fits.
static double FitChroma(double L, double C, double hueDeg) {
    double rgb[3];
    OklchToLinearSRGB(L, C, hueDeg, rgb);
    if (InGamut(rgb)) return C;
    double lo = 0, hi = C;
    for (int i = 0; i < 20; i++) {
        double mid = (lo + hi) / 2;
        OklchToLinearSRGB(L, mid, hueDeg, rgb);
        if (InGamut(rgb)) lo = mid; else hi = mid;
    }
    return lo;
}

// OKLab (L, a, b) of the on-screen color for an OKLCH point.
static void OklchToOklab(double L, double C, double hueDeg, double lab[3]) {
    double c = FitChroma(L, C, hueDeg), hr = hueDeg * M_PI / 180.0;
    lab[0] = L; lab[1] = c * cos(hr); lab[2] = c * sin(hr);
}

// OKLab of any NSColor (used for colors pinned in colors.json).
static void NSColorToOklab(NSColor *color, double lab[3]) {
    NSColor *c = [color colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
    double v[3] = { c.redComponent, c.greenComponent, c.blueComponent };
    for (int i = 0; i < 3; i++)
        v[i] = v[i] <= 0.04045 ? v[i] / 12.92 : pow((v[i] + 0.055) / 1.055, 2.4);
    double l = cbrt(0.4122214708 * v[0] + 0.5363325363 * v[1] + 0.0514459929 * v[2]);
    double m = cbrt(0.2119034982 * v[0] + 0.6806995451 * v[1] + 0.1073969566 * v[2]);
    double s = cbrt(0.0883024619 * v[0] + 0.2817188376 * v[1] + 0.6299787005 * v[2]);
    lab[0] = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s;
    lab[1] = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s;
    lab[2] = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s;
}

static double LabDistance(const double a[3], const double b[3]) {
    double d0 = a[0] - b[0], d1 = a[1] - b[1], d2 = a[2] - b[2];
    return sqrt(d0 * d0 + d1 * d1 + d2 * d2);
}

// An sRGB color for the OKLCH point, pulled in toward gray if needed to fit.
static NSColor *OklchColor(double L, double C, double hueDeg) {
    double rgb[3];
    OklchToLinearSRGB(L, FitChroma(L, C, hueDeg), hueDeg, rgb);
    return [NSColor colorWithSRGBRed:SRGBEncode(rgb[0])
                               green:SRGBEncode(rgb[1])
                                blue:SRGBEncode(rgb[2])
                               alpha:1.0];
}

#pragma mark - Menu-bar icon

// A tiny window: white inside, a green outline (gray when borders are off),
// and rows of black dots standing in for text.
static NSImage *MenuBarIcon(BOOL on) {
    NSImage *img = [NSImage imageWithSize:NSMakeSize(20, 16) flipped:YES
                           drawingHandler:^BOOL(NSRect r) {
        NSRect box = NSInsetRect(r, 1.5, 1.5);
        NSBezierPath *outline = [NSBezierPath bezierPathWithRoundedRect:box xRadius:3 yRadius:3];
        [[NSColor whiteColor] setFill];
        [outline fill];
        [(on ? [NSColor systemGreenColor] : [NSColor systemGrayColor]) setStroke];
        outline.lineWidth = 2;
        [outline stroke];
        // Three "lines of text" of different lengths, as dots.
        [[NSColor blackColor] setFill];
        const int dotsPerRow[] = { 5, 4, 3 };
        for (int row = 0; row < 3; row++) {
            CGFloat y = 5 + row * 3;
            for (int i = 0; i < dotsPerRow[row]; i++) {
                CGFloat x = 5 + i * 2.5;
                [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x - 0.75, y - 0.75, 1.5, 1.5)] fill];
            }
        }
        return YES;
    }];
    img.template = NO; // keep the colors; don't let macOS recolor it
    return img;
}

#pragma mark - Border view

// Draws a ring *outside* the target window: the overlay is larger than the
// window by thickX on the left/right and thickY on the top/bottom, and the
// window's own rect (inset by that much) is left transparent.
@interface BorderView : NSView
@property(nonatomic, strong) NSColor *color;
@property(nonatomic) CGFloat thickX;
@property(nonatomic) CGFloat thickY;
@end

@implementation BorderView
- (BOOL)isOpaque { return NO; }
- (void)drawRect:(NSRect)dirtyRect {
    [[NSColor clearColor] set];
    NSRectFill(self.bounds);
    NSRect inner = NSInsetRect(self.bounds, self.thickX, self.thickY);
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:self.bounds
                                                        xRadius:kCornerRadius + self.thickX
                                                        yRadius:kCornerRadius + self.thickY];
    [path appendBezierPath:[NSBezierPath bezierPathWithRoundedRect:inner
                                                           xRadius:kCornerRadius
                                                           yRadius:kCornerRadius]];
    path.windingRule = NSWindingRuleEvenOdd;
    [(self.color ?: [NSColor systemRedColor]) set];
    [path fill];
}
@end

#pragma mark - Border window

@interface BorderWindow : NSWindow
@end

@implementation BorderWindow
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
// Place the overlay exactly where told — don't let AppKit shift it to keep a
// title bar on screen (it has none), which otherwise causes a visible offset.
- (NSRect)constrainFrameRect:(NSRect)frameRect toScreen:(NSScreen *)screen {
    return frameRect;
}
@end

#pragma mark - App delegate

@interface AppDelegate : NSObject <NSApplicationDelegate>
@property(nonatomic, strong) NSStatusItem *statusItem;
@property(nonatomic, strong) NSTimer *timer;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, BorderWindow *> *overlays;
@property(nonatomic, strong) NSDictionary<NSString *, NSString *> *configColors;
@property(nonatomic, strong) NSArray<NSColor *> *palette;
@property(nonatomic) BOOL enabled;
@property(nonatomic) BOOL anyShade;
@property(nonatomic) BOOL perSpace;
@property(nonatomic) double thickness; // percent of screen, see kThicknessDefault
@property(nonatomic) double rate;      // checks per second, see kRateDefault
@property(nonatomic) double minWidth, minHeight;
@property(nonatomic, strong) NSSet<NSString *> *skipApps; // from the skipApps setting
@property(nonatomic, copy) NSString *lastOrder;
// space ID → (app name → index into candidates)
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSMutableDictionary<NSString *, NSNumber *> *> *spaceColors;
@end

// One possible per-space color.
typedef struct { double L, C, H; double lab[3]; } Candidate;
static Candidate *gCandidates = NULL;
static int gCandidateCount = 0;

static void BuildCandidates(void) {
    const int nC = sizeof(kShadeChromas) / sizeof(kShadeChromas[0]);
    const int nL = sizeof(kShadeLightnesses) / sizeof(kShadeLightnesses[0]);
    const int nH = 360 / kSpaceHueStep;
    gCandidates = calloc((size_t)(nH * nC * nL), sizeof(Candidate));
    for (int h = 0; h < nH; h++)
        for (int c = 0; c < nC; c++)
            for (int l = 0; l < nL; l++) {
                Candidate *k = &gCandidates[gCandidateCount++];
                k->L = kShadeLightnesses[l]; k->C = kShadeChromas[c]; k->H = h * kSpaceHueStep;
                OklchToOklab(k->L, k->C, k->H, k->lab);
            }
}

@implementation AppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    self.overlays = [NSMutableDictionary dictionary];
    self.enabled = YES;
    NSUserDefaults *defs = [NSUserDefaults standardUserDefaults];
    [defs registerDefaults:@{ kAnyShadePrefKey : @(kAnyShadeDefault),
                              kPerSpacePrefKey : @(kPerSpaceDefault),
                              @"thickness" : @(kThicknessDefault),
                              @"rate" : @(kRateDefault),
                              @"minWidth" : @(kMinWidthDefault),
                              @"minHeight" : @(kMinHeightDefault) }];
    // Command-line "-name value" arguments land in NSUserDefaults too (they
    // override the saved value for this run only).
    self.thickness = [self setting:@"thickness" dflt:kThicknessDefault min:0.001 max:kThicknessMax];
    self.rate = [self setting:@"rate" dflt:kRateDefault min:kRateMin max:kRateMax];
    self.minWidth = [self setting:@"minWidth" dflt:kMinWidthDefault min:0 max:10000];
    self.minHeight = [self setting:@"minHeight" dflt:kMinHeightDefault min:0 max:10000];
    NSMutableSet<NSString *> *skip = [NSMutableSet set];
    id skipVal = [defs objectForKey:@"skipApps"];
    if ([skipVal isKindOfClass:[NSString class]]) skipVal = @[ skipVal ]; // a single name
    if ([skipVal isKindOfClass:[NSArray class]]) {
        for (id s in skipVal) if ([s isKindOfClass:[NSString class]]) [skip addObject:s];
    } else if (skipVal) {
        NSLog(@"window-border: ignoring skipApps %@ (expected a list of app names)", skipVal);
    }
    self.skipApps = skip;
    self.anyShade = [defs boolForKey:kAnyShadePrefKey];
    self.perSpace = [defs boolForKey:kPerSpacePrefKey];
    self.spaceColors = [NSMutableDictionary dictionary];
    BuildCandidates();
    // Redraw right after a space switch instead of waiting for the next check,
    // and once more shortly after, since the window list can lag the switch.
    [[NSWorkspace sharedWorkspace].notificationCenter
        addObserver:self selector:@selector(spaceChanged:)
               name:NSWorkspaceActiveSpaceDidChangeNotification object:nil];
    self.palette = @[
        [NSColor systemRedColor], [NSColor systemOrangeColor], [NSColor systemYellowColor],
        [NSColor systemGreenColor], [NSColor systemTealColor], [NSColor systemBlueColor],
        [NSColor systemIndigoColor], [NSColor systemPurpleColor], [NSColor systemPinkColor],
        [NSColor systemBrownColor], [NSColor systemCyanColor], [NSColor systemMintColor],
    ];
    [self loadConfig];
    [self setupMenu];

    self.timer = [NSTimer scheduledTimerWithTimeInterval:1.0 / self.rate
                                                  target:self
                                                selector:@selector(tick)
                                                userInfo:nil
                                                 repeats:YES];
    [[NSRunLoop currentRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
}

// A number setting from the command line or `defaults`, or dflt if it's
// missing, not a number, or outside [min, max].
- (double)setting:(NSString *)key dflt:(double)dflt min:(double)min max:(double)max {
    id v = [[NSUserDefaults standardUserDefaults] objectForKey:key];
    double d = [v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : NAN;
    if (d >= min && d <= max) return d;
    NSLog(@"window-border: ignoring %@ = %@ (must be %g to %g); using %g", key, v, min, max, dflt);
    return dflt;
}

#pragma mark Menu

- (void)setupMenu {
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    self.statusItem.button.image = MenuBarIcon(YES);
    NSMenu *menu = [[NSMenu alloc] init];
    [menu addItemWithTitle:@"Borders On/Off" action:@selector(toggle:) keyEquivalent:@""];
    [menu addItemWithTitle:@"Reload Colors" action:@selector(reloadColors:) keyEquivalent:@""];
    NSMenuItem *shade = [menu addItemWithTitle:@"Use Any Shade" action:@selector(toggleAnyShade:) keyEquivalent:@""];
    shade.state = self.anyShade ? NSControlStateValueOn : NSControlStateValueOff;
    NSMenuItem *space = [menu addItemWithTitle:@"Separate Colors per Space" action:@selector(togglePerSpace:) keyEquivalent:@""];
    space.state = self.perSpace ? NSControlStateValueOn : NSControlStateValueOff;
    NSMenuItem *login = [menu addItemWithTitle:@"Open at Login" action:@selector(toggleLogin:) keyEquivalent:@""];
    login.state = [self loginEnabled] ? NSControlStateValueOn : NSControlStateValueOff;
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Quit" action:@selector(quit:) keyEquivalent:@"q"];
    for (NSMenuItem *item in menu.itemArray) item.target = self;
    self.statusItem.menu = menu;
}

- (BOOL)loginEnabled {
    if (@available(macOS 13.0, *)) {
        return SMAppService.mainAppService.status == SMAppServiceStatusEnabled;
    }
    return NO;
}

- (void)toggleLogin:(NSMenuItem *)sender {
    if (@available(macOS 13.0, *)) {
        NSError *err = nil;
        if (self.loginEnabled) {
            [SMAppService.mainAppService unregisterAndReturnError:&err];
        } else {
            [SMAppService.mainAppService registerAndReturnError:&err];
        }
        if (err) NSLog(@"login item error: %@", err);
        sender.state = [self loginEnabled] ? NSControlStateValueOn : NSControlStateValueOff;
    }
}

- (void)toggleAnyShade:(NSMenuItem *)sender {
    self.anyShade = !self.anyShade;
    [[NSUserDefaults standardUserDefaults] setBool:self.anyShade forKey:kAnyShadePrefKey];
    sender.state = self.anyShade ? NSControlStateValueOn : NSControlStateValueOff;
    [self tick]; // repaint now instead of on the next check
}

- (void)togglePerSpace:(NSMenuItem *)sender {
    self.perSpace = !self.perSpace;
    [[NSUserDefaults standardUserDefaults] setBool:self.perSpace forKey:kPerSpacePrefKey];
    sender.state = self.perSpace ? NSControlStateValueOn : NSControlStateValueOff;
    [self.spaceColors removeAllObjects];
    [self tick];
}

- (void)spaceChanged:(NSNotification *)note {
    [self tick];
    [self performSelector:@selector(tick) withObject:nil afterDelay:0.15];
}

- (void)toggle:(id)sender {
    self.enabled = !self.enabled;
    if (!self.enabled) [self clearOverlays];
    self.statusItem.button.image = MenuBarIcon(self.enabled);
}

- (void)reloadColors:(id)sender {
    [self loadConfig];
    [self.spaceColors removeAllObjects]; // re-pick around any new pinned colors
    [self tick];
}

- (void)quit:(id)sender {
    [self clearOverlays];
    [NSApp terminate:nil];
}

#pragma mark Config

- (void)loadConfig {
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@".config/window-border/colors.json"];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) { self.configColors = @{}; return; }
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    self.configColors = [obj isKindOfClass:[NSDictionary class]] ? obj : @{};
}

- (NSColor *)colorFromHex:(NSString *)hex {
    NSString *s = [hex stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if ([s hasPrefix:@"#"]) s = [s substringFromIndex:1];
    if (s.length != 6) return nil;
    unsigned int v = 0;
    if (![[NSScanner scannerWithString:s] scanHexInt:&v]) return nil;
    return [NSColor colorWithSRGBRed:((v >> 16) & 0xFF) / 255.0
                               green:((v >> 8) & 0xFF) / 255.0
                                blue:(v & 0xFF) / 255.0
                               alpha:1.0];
}

- (NSColor *)colorForApp:(NSString *)name {
    if (name.length == 0) name = @"?";
    NSString *hex = self.configColors[name];
    if (hex) {
        NSColor *c = [self colorFromHex:hex];
        if (c) return c;
    }
    // Same app name → same color on every launch.
    if (self.anyShade) {
        // Hue, chroma and lightness each use different parts of the hash.
        double L, C, H;
        [self hashOklchFor:name L:&L C:&C H:&H];
        return OklchColor(L, C, H);
    }
    return self.palette[[self stableHash:name] % self.palette.count];
}

// Colors for all the apps on screen now (i.e. in the current space).
- (NSDictionary<NSString *, NSColor *> *)colorsForOwners:(NSArray<NSString *> *)owners {
    NSMutableDictionary<NSString *, NSColor *> *out = [NSMutableDictionary dictionary];
    if (!(self.anyShade && self.perSpace) || gCandidateCount == 0) {
        for (NSString *o in owners) out[o] = [self colorForApp:o];
        return out;
    }

    NSNumber *space = @(CGSGetActiveSpace(CGSMainConnectionID()));
    NSMutableDictionary<NSString *, NSNumber *> *assigned = self.spaceColors[space];
    if (!assigned) { assigned = [NSMutableDictionary dictionary]; self.spaceColors[space] = assigned; }

    // Colors already in use in this space: pinned apps and apps already assigned.
    double (*used)[3] = calloc(owners.count + 1, sizeof(double[3]));
    int nUsed = 0;
    NSMutableArray<NSString *> *todo = [NSMutableArray array];
    for (NSString *o in owners) {
        NSString *hex = self.configColors[o];
        NSColor *pinned = hex ? [self colorFromHex:hex] : nil;
        if (pinned) {
            out[o] = pinned;
            NSColorToOklab(pinned, used[nUsed++]);
        } else if (assigned[o]) {
            Candidate *k = &gCandidates[assigned[o].intValue];
            out[o] = OklchColor(k->L, k->C, k->H);
            memcpy(used[nUsed++], k->lab, sizeof(double[3]));
        } else {
            [todo addObject:o];
        }
    }

    // New apps: farthest candidate from everything in use; on near-ties, the
    // one closest to the app's usual hash color, so results are repeatable.
    for (NSString *o in todo) {
        double want[3], wL, wC, wH;
        [self hashOklchFor:o L:&wL C:&wC H:&wH];
        OklchToOklab(wL, wC, wH, want);
        double bestSep = -1;
        for (int i = 0; i < gCandidateCount; i++) {
            double sep = 1e9;
            for (int j = 0; j < nUsed; j++) sep = MIN(sep, LabDistance(gCandidates[i].lab, used[j]));
            bestSep = MAX(bestSep, sep);
        }
        int best = 0;
        double bestWant = 1e9;
        for (int i = 0; i < gCandidateCount; i++) {
            double sep = 1e9;
            for (int j = 0; j < nUsed; j++) sep = MIN(sep, LabDistance(gCandidates[i].lab, used[j]));
            if (sep < bestSep - 0.01) continue; // not among the most separated
            double d = LabDistance(gCandidates[i].lab, want);
            if (d < bestWant) { bestWant = d; best = i; }
        }
        assigned[o] = @(best);
        Candidate *k = &gCandidates[best];
        out[o] = OklchColor(k->L, k->C, k->H);
        memcpy(used[nUsed++], k->lab, sizeof(double[3]));
    }
    free(used);
    return out;
}

// The app's usual OKLCH point, from a hash of its name.
- (void)hashOklchFor:(NSString *)name L:(double *)L C:(double *)C H:(double *)H {
    uint32_t h = [self stableHash:name];
    const uint32_t nC = sizeof(kShadeChromas) / sizeof(kShadeChromas[0]);
    const uint32_t nL = sizeof(kShadeLightnesses) / sizeof(kShadeLightnesses[0]);
    *H = h % 360; h /= 360;
    *C = kShadeChromas[h % nC]; h /= nC;
    *L = kShadeLightnesses[h % nL];
}

// FNV-1a over the UTF-8 bytes. Unlike -[NSString hash], this is guaranteed to
// give the same value on every run and macOS version.
- (uint32_t)stableHash:(NSString *)s {
    uint32_t h = 2166136261u;
    for (const unsigned char *p = (const unsigned char *)s.UTF8String; p && *p; p++) {
        h ^= *p;
        h *= 16777619u;
    }
    return h;
}

#pragma mark Window tracking

- (CGFloat)primaryHeight {
    NSArray<NSScreen *> *screens = [NSScreen screens];
    return screens.count ? NSHeight(screens[0].frame) : 0;
}

// The app's real name. Some apps (e.g. SplashID Safe) show up in CGWindowList
// with a placeholder owner name like "[ App 0/24610679 pid=80120 ]", which
// changes every launch and can't be pinned in colors.json. Such apps may also
// have an empty localizedName, so fall back to the .app file name, then the
// executable name, and only last to the window list's name.
- (NSString *)appNameForPid:(pid_t)pid fallback:(NSString *)fallback {
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    NSString *name = app.localizedName;
    if (!name.length) name = app.bundleURL.lastPathComponent.stringByDeletingPathExtension;
    if (!name.length) name = app.executableURL.lastPathComponent;
    return name.length ? name : (fallback ?: @"");
}

// Frame of the screen holding the middle of the window (Cocoa coordinates);
// falls back to the screen it overlaps most, then the primary screen.
- (NSRect)screenFrameFor:(NSRect)frame {
    NSPoint mid = NSMakePoint(NSMidX(frame), NSMidY(frame));
    NSScreen *best = nil;
    CGFloat bestArea = 0;
    for (NSScreen *s in [NSScreen screens]) {
        if (NSPointInRect(mid, s.frame)) return s.frame;
        NSRect i = NSIntersectionRect(s.frame, frame);
        CGFloat area = NSWidth(i) * NSHeight(i);
        if (area > bestArea) { bestArea = area; best = s; }
    }
    if (best) return best.frame;
    NSArray<NSScreen *> *screens = [NSScreen screens];
    return screens.count ? screens[0].frame : NSMakeRect(0, 0, 1440, 900);
}

- (BOOL)shouldSkipOwner:(NSString *)name {
    static NSSet *skip;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        skip = [NSSet setWithArray:@[ @"Window Server", @"WindowManager", @"Dock",
                                      @"Control Center", @"Notification Center", @"Spotlight" ]];
    });
    return [skip containsObject:name] || [self.skipApps containsObject:name];
}

- (void)tick {
    if (!self.enabled) return;

    CFArrayRef listRef = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    NSArray *windows = CFBridgingRelease(listRef);
    CGFloat primaryHeight = [self primaryHeight];
    pid_t myPid = getpid();
    NSMutableSet<NSNumber *> *live = [NSMutableSet set];
    NSMutableArray<NSNumber *> *order = [NSMutableArray array];
    BOOL dirty = NO;

    // Pass 1: the windows to outline, front to back.
    NSMutableArray<NSNumber *> *wids = [NSMutableArray array];
    NSMutableArray<NSString *> *owners = [NSMutableArray array];
    NSMutableArray<NSValue *> *frames = [NSMutableArray array];
    NSMutableOrderedSet<NSString *> *apps = [NSMutableOrderedSet orderedSet];
    for (NSDictionary *w in windows) {
        if ([w[(id)kCGWindowLayer] intValue] != 0) continue;            // normal windows only
        if ([w[(id)kCGWindowOwnerPID] intValue] == myPid) continue;     // skip our own
        NSNumber *alpha = w[(id)kCGWindowAlpha];
        if (alpha && alpha.doubleValue <= 0.01) continue;
        NSString *owner = [self appNameForPid:[w[(id)kCGWindowOwnerPID] intValue]
                                     fallback:w[(id)kCGWindowOwnerName]];
        if ([self shouldSkipOwner:owner]) continue;

        CGRect bounds = CGRectZero;
        CGRectMakeWithDictionaryRepresentation((CFDictionaryRef)w[(id)kCGWindowBounds], &bounds);
        if (bounds.size.width < self.minWidth || bounds.size.height < self.minHeight) continue; // skip tiny

        NSNumber *wid = w[(id)kCGWindowNumber];
        NSRect frame = NSMakeRect(bounds.origin.x,
                                  primaryHeight - bounds.origin.y - bounds.size.height,
                                  bounds.size.width, bounds.size.height);
        [wids addObject:wid];
        [owners addObject:owner];
        [frames addObject:[NSValue valueWithRect:frame]];
        [apps addObject:owner];
    }

    // Colors for every app in this space at once, so they can be kept apart.
    NSDictionary<NSString *, NSColor *> *colors = [self colorsForOwners:apps.array];

    // Pass 2: create, move and recolor the overlays.
    for (NSUInteger i = 0; i < wids.count; i++) {
        NSNumber *wid = wids[i];
        NSString *owner = owners[i];
        NSRect frame = frames[i].rectValue;
        [live addObject:wid];
        [order addObject:wid];

        NSRect scr = [self screenFrameFor:frame];
        CGFloat tx = MAX(kMinEdge, round(NSWidth(scr) * self.thickness / 100.0));
        CGFloat ty = MAX(kMinEdge, round(NSHeight(scr) * self.thickness / 100.0));
        frame = NSInsetRect(frame, -tx, -ty); // overlay surrounds the window

        BorderWindow *ov = self.overlays[wid];
        if (!ov) {
            ov = [[BorderWindow alloc] initWithContentRect:frame
                                                 styleMask:NSWindowStyleMaskBorderless
                                                   backing:NSBackingStoreBuffered
                                                     defer:NO];
            ov.opaque = NO;
            ov.backgroundColor = [NSColor clearColor];
            ov.hasShadow = NO;
            ov.ignoresMouseEvents = YES;
            ov.level = NSNormalWindowLevel;
            ov.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                    NSWindowCollectionBehaviorStationary |
                                    NSWindowCollectionBehaviorIgnoresCycle;
            BorderView *bv = [[BorderView alloc] initWithFrame:(NSRect){NSZeroPoint, frame.size}];
            bv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            ov.contentView = bv;
            self.overlays[wid] = ov;
            dirty = YES;
        }

        if (!NSEqualRects(ov.frame, frame)) { [ov setFrame:frame display:YES]; dirty = YES; }
        BorderView *bv = (BorderView *)ov.contentView;
        NSColor *color = colors[owner];
        if (![bv.color isEqual:color]) { bv.color = color; [bv setNeedsDisplay:YES]; }
        if (bv.thickX != tx || bv.thickY != ty) {
            bv.thickX = tx; bv.thickY = ty; [bv setNeedsDisplay:YES];
        }
    }

    // Re-stack overlays above their windows whenever anything moved or the
    // window order changed (a dragged/activated window jumps above its overlay,
    // so the overlay must be lifted back on top). When the screen is fully
    // static we skip this, so there's no idle churn or jank.
    NSString *signature = [order componentsJoinedByString:@","];
    if (![signature isEqualToString:self.lastOrder]) { dirty = YES; self.lastOrder = signature; }
    if (dirty) {
        for (NSNumber *wid in order) {
            [self.overlays[wid] orderWindow:NSWindowAbove relativeTo:wid.integerValue];
        }
    }

    // The frontmost (active) window jumps above its overlay on every click/keypress,
    // so keep just that one lifted every frame. It's a single call, so no churn.
    if (order.count > 0) {
        NSNumber *front = order.firstObject;
        [self.overlays[front] orderWindow:NSWindowAbove relativeTo:front.integerValue];
    }

    // Drop overlays for windows that are gone.
    for (NSNumber *key in self.overlays.allKeys) {
        if (![live containsObject:key]) {
            [self.overlays[key] orderOut:nil];
            [self.overlays removeObjectForKey:key];
        }
    }
}

- (void)clearOverlays {
    for (BorderWindow *ov in self.overlays.allValues) [ov orderOut:nil];
    [self.overlays removeAllObjects];
}

@end

static NSString *HelpText(void) {
    return [NSString stringWithFormat:
        @"window-border: a colored outline around every window, one color per app.\n"
        @"\n"
        @"Usage:\n"
        @"  open WindowBorder.app --args [settings]\n"
        @"  WindowBorder.app/Contents/MacOS/WindowBorder [settings]\n"
        @"\n"
        @"Settings (command line: this run only; `defaults write` keeps them):\n"
        @"  -thickness N   border thickness, %% of screen size (default %g, max %g)\n"
        @"  -rate N        window checks per second (default %g, %g to %g)\n"
        @"  -minWidth N    skip windows narrower than N points (default %g)\n"
        @"  -minHeight N   skip windows shorter than N points (default %g)\n"
        @"  -skipApps '(\"App One\", \"App Two\")'   app names never to outline\n"
        @"  -h, -help, --help   show this help and quit\n"
        @"\n"
        @"Keep a setting, including at login:\n"
        @"  defaults write local.windowborder thickness -float 0.8\n"
        @"  defaults write local.windowborder skipApps -array ChatGPT Notes\n"
        @"Remove one:\n"
        @"  defaults delete local.windowborder skipApps\n"
        @"\n"
        @"Pinned colors: ~/.config/window-border/colors.json  ({\"Safari\": \"#1E90FF\"})\n",
        kThicknessDefault, kThicknessMax, kRateDefault, kRateMin, kRateMax,
        kMinWidthDefault, kMinHeightDefault];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        for (int i = 1; i < argc; i++) {
            if (strcmp(argv[i], "-h") && strcmp(argv[i], "-help") && strcmp(argv[i], "--help")) continue;
            if (isatty(STDOUT_FILENO)) {
                fputs(HelpText().UTF8String, stdout);
            } else {
                // Started with `open`, so there's no terminal: show it in a dialog.
                [NSApplication sharedApplication];
                [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
                [NSApp activateIgnoringOtherApps:YES];
                NSAlert *alert = [[NSAlert alloc] init];
                alert.messageText = @"WindowBorder help";
                alert.informativeText = HelpText();
                [alert runModal];
            }
            return 0;
        }
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        AppDelegate *delegate = [[AppDelegate alloc] init];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
