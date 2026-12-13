// kindle_vd — віртуальний дисплей під Kindle (HiDPI 2x) + захоплення кадрів у сірий PNG.
// Основа: ~/aed-screen/virtualdisplay/aed_vd.m (приватний CGVirtualDisplay, arrange_extended).
//
// Збірка: clang -fobjc-arc -framework Foundation -framework CoreGraphics -framework ImageIO \
//               -o kindle_vd kindle_vd.m
// Запуск: kindle_vd <pxW> <pxH> [hidpi 0|1] [ppi] [name]
//         kindle_vd cap [displayID|0]     — без віртуального дисплея, лише захоплення (0 = головний)
// stdout: DISPLAY_ID <id>  (або CAP_READY <id> у режимі cap)
// stdin-команди (по рядку):
//   INFO                                  -> INFO <did> <pxW> <pxH> <ptW> <ptH> <originX> <originY>
//   TOUCH move|click|rclick|scroll|drag <fx> <fy> [a1 a2]   (координати кадру; click a1=кількість, scroll a1=dx a2=dy, drag a1,a2=ціль)
//   CURSOR                                -> CURSOR <x> <y> (глобальні пункти)
//   TYPE <base64 utf8>                    -> TYPED <n>   (unicode-натискання; \n = Return)
//   KEY return|backspace|tab|escape|space|left|right|up|down -> KEYED <name>
//   CURSOR_SHOW 0|1                       -> чи малювати курсор у кадрі (типово 1)
//   RESIZE <pxW> <pxH>                    -> RESIZED <pxW> <pxH> 0 restart-required (ресайз = перезапуск процесу)
//   CAP <path> [rot 0|90|270] [contrast%] [force 0|1] [cropW cropH] [invert 0|1] [outW outH]
//        crop до повороту (верхній лівий кут); outW/outH = масштабування готового кадру під viewport
//                                         -> FRAME <path> <w> <h> <hash> <changed> <ms>
//   QUIT

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <ApplicationServices/ApplicationServices.h>
#include <dlfcn.h>
#include <unistd.h>
#include <pthread.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(NSUInteger)w height:(NSUInteger)h refreshRate:(double)r;
@property(readonly) NSUInteger width;
@property(readonly) NSUInteger height;
@property(readonly) double refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
- (instancetype)init;
@property(retain) NSArray<CGVirtualDisplayMode *> *modes;
@property unsigned int hiDPI;
@end

@interface CGVirtualDisplayDescriptor : NSObject
- (instancetype)init;
@property(retain) dispatch_queue_t queue;
@property(copy) NSString *name;
@property CGSize sizeInMillimeters;
@property unsigned int maxPixelsWide;
@property unsigned int maxPixelsHigh;
@property CGPoint redPrimary;
@property CGPoint greenPrimary;
@property CGPoint bluePrimary;
@property CGPoint whitePoint;
@property unsigned int serialNum;
@property unsigned int productID;
@property unsigned int vendorID;
@property(copy) void (^terminationHandler)(id, id);
@end

@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property(readonly) unsigned int displayID;
@end

static CGVirtualDisplay *gDisplay = nil;
static Class gSetCls = nil, gModeCls = nil;
static volatile int gResizing = 0;
static unsigned int gHiDPI = 1;
static CGDirectDisplayID gDid = 0;
static uint64_t gLastHash = 0;
static int gLastRot = 0, gLastCropW = 0, gLastCropH = 0;   // геометрія останнього кадру для TOUCH
static size_t gRotW = 0, gRotH = 0, gOutW = 0, gOutH = 0;      // розмір кадру після повороту і після масштабування
static double gPpi = 300.0;
static NSString *gName = nil;
static CGDirectDisplayID gPreMain = 0;
static unsigned int gGen = 0;

// ---- Розкладка: розірвати дзеркало, поставити праворуч, головним лишити попередній екран.
static void arrange_extended(CGDirectDisplayID vd, CGDirectDisplayID keepMain) {
    for (int attempt = 0; attempt < 25; attempt++) {
        CGDirectDisplayID active[16]; uint32_t n = 0;
        CGGetActiveDisplayList(16, active, &n);
        double rightEdge = 0;
        for (uint32_t i = 0; i < n; i++) {
            if (active[i] == vd) continue;
            CGRect r = CGDisplayBounds(active[i]);
            if (CGRectGetMaxX(r) > rightEdge) rightEdge = CGRectGetMaxX(r);
        }
        CGDisplayConfigRef cfg;
        if (CGBeginDisplayConfiguration(&cfg) != kCGErrorSuccess) { usleep(120000); continue; }
        CGConfigureDisplayMirrorOfDisplay(cfg, vd, kCGNullDirectDisplay);
        if (keepMain) CGConfigureDisplayMirrorOfDisplay(cfg, keepMain, kCGNullDirectDisplay);
        if (keepMain) CGConfigureDisplayOrigin(cfg, keepMain, 0, 0);
        CGConfigureDisplayOrigin(cfg, vd, (int32_t)rightEdge, 0);
        CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
        usleep(220000);
        if (!CGDisplayIsInMirrorSet(vd)) return;
    }
    fprintf(stderr, "WARN: дисплей лишився у дзеркалі\n");
}

// ---- Список режимів у stderr (діагностика) і вибір режиму за ПІКСЕЛЬНИМ розміром.
// Перевага: режим з backing == pxW×pxH і логічним розміром удвічі меншим (HiDPI 2x).
static BOOL select_mode(CGDirectDisplayID did, unsigned int pxW, unsigned int pxH) {
    CFStringRef k = kCGDisplayShowDuplicateLowResolutionModes;
    CFDictionaryRef opts = CFDictionaryCreate(NULL, (const void **)&k, (const void **)&kCFBooleanTrue, 1,
                                              &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    BOOL switched = NO;
    for (int t = 0; t < 25 && !switched; t++) {
        CFArrayRef modes = CGDisplayCopyAllDisplayModes(did, opts);
        if (modes) {
            CGDisplayModeRef best = NULL; int bestScore = -1;
            for (CFIndex i = 0; i < CFArrayGetCount(modes); i++) {
                CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
                size_t pw = CGDisplayModeGetPixelWidth(m), ph = CGDisplayModeGetPixelHeight(m);
                size_t lw = CGDisplayModeGetWidth(m), lh = CGDisplayModeGetHeight(m);
                int usable = (int)CGDisplayModeIsUsableForDesktopGUI(m);
                if (t == 0) fprintf(stderr, "MODE %zux%zu px, %zux%zu pt usable=%d\n", pw, ph, lw, lh, usable);
                if (pw != pxW || ph != pxH || !usable) continue;   // лише usable: інакше Complete дає 1001
                int score = (lw * 2 == pw) ? 2 : 1;
                if (gHiDPI == 0) score = (lw == pw) ? 2 : 1;
                if (score > bestScore) { bestScore = score; best = m; }
            }
            if (best) {
                CGDisplayConfigRef cfg;
                if (CGBeginDisplayConfiguration(&cfg) == kCGErrorSuccess) {
                    CGError e1 = CGConfigureDisplayWithDisplayMode(cfg, did, best, NULL);
                    CGError e2 = CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
                    fprintf(stderr, "configure %zux%zu px / %zux%zu pt: e1=%d e2=%d usable=%d\n",
                            CGDisplayModeGetPixelWidth(best), CGDisplayModeGetPixelHeight(best),
                            CGDisplayModeGetWidth(best), CGDisplayModeGetHeight(best), (int)e1, (int)e2,
                            (int)CGDisplayModeIsUsableForDesktopGUI(best));
                    switched = (e1 == kCGErrorSuccess && e2 == kCGErrorSuccess);
                }
            }
            CFRelease(modes);
        }
        if (!switched) usleep(120000);
    }
    CFRelease(opts);
    return switched;
}

static NSArray *modes_for(unsigned int pxW, unsigned int pxH) {
    // Обидва записи: і піксельний, і половинний — щоб не залежати від семантики
    // (пункти чи пікселі) поля width у CGVirtualDisplayMode при hiDPI=1.
    CGVirtualDisplayMode *a = [[gModeCls alloc] initWithWidth:pxW height:pxH refreshRate:60.0];
    if (gHiDPI && pxW % 2 == 0 && pxH % 2 == 0) {
        CGVirtualDisplayMode *b = [[gModeCls alloc] initWithWidth:pxW/2 height:pxH/2 refreshRate:60.0];
        return @[a, b];
    }
    return @[a];
}



// Справжній піксельний розмір активного режиму (CGDisplayPixelsWide у HiDPI віддає пункти).
static void pixel_size(CGDirectDisplayID did, size_t *pw, size_t *ph) {
    CGDisplayModeRef m = CGDisplayCopyDisplayMode(did);
    if (m) { *pw = CGDisplayModeGetPixelWidth(m); *ph = CGDisplayModeGetPixelHeight(m); CGDisplayModeRelease(m); }
    else { *pw = CGDisplayPixelsWide(did); *ph = CGDisplayPixelsHigh(did); }
}

static SCContentFilter *gFilter = nil;
static SCStreamConfiguration *gCfg = nil;
static CGDirectDisplayID gFilterDid = 0;
static size_t gCfgW = 0, gCfgH = 0;
static BOOL gShowCursor = YES;
static CGPoint gLastCursorPoint = {0, 0};
static BOOL gHasLastCursor = NO;
static BOOL gSCKFailed = NO;
static pid_t gLastActiveKindlePid = 0;

static BOOL ensure_filter(CGDirectDisplayID did) {
    if (gSCKFailed) return NO;
    size_t pw = 0, ph = 0; pixel_size(did, &pw, &ph);
    if (gFilter && gFilterDid == did && gCfgW == pw && gCfgH == ph) return YES;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block SCContentFilter *newFilter = nil;
    __block NSError *err = nil;
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:YES
        completionHandler:^(SCShareableContent *c, NSError *e) {
            err = e;
            if (c) {
                for (SCDisplay *d in c.displays) {
                    if (d.displayID == did) {
                        newFilter = [[SCContentFilter alloc] initWithDisplay:d excludingWindows:@[]];
                        break;
                    }
                }
            }
            dispatch_semaphore_signal(sem);
        }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 350 * NSEC_PER_MSEC));
    if (!newFilter) {
        gSCKFailed = YES;
        fprintf(stderr, "INFO: SCShareableContent unavailable (%s), using fast CGDisplayCreateImage\n",
                err ? err.localizedDescription.UTF8String : "display not listed");
        return NO;
    }
    gFilter = newFilter;
    gCfg = [[SCStreamConfiguration alloc] init];
    gCfg.width = pw; gCfg.height = ph;
    gCfg.pixelFormat = kCVPixelFormatType_32BGRA;
    gCfg.showsCursor = NO;
    gCfg.captureResolution = SCCaptureResolutionBest;
    gCfgW = pw; gCfgH = ph; gFilterDid = did;
    return YES;
}

static CGImageRef grab_display(CGDirectDisplayID did) {
    if (!gSCKFailed && ensure_filter(did)) {
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block CGImageRef out = NULL;
        [SCScreenshotManager captureImageWithFilter:gFilter configuration:gCfg
            completionHandler:^(CGImageRef img, NSError *e) {
                if (img) out = CGImageRetain(img);
                else {
                    fprintf(stderr, "ERROR SCK capture: %s\n", e ? e.localizedDescription.UTF8String : "nil");
                    gSCKFailed = YES;
                }
                dispatch_semaphore_signal(sem);
            }];
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC));
        if (out) return out;
    }
    typedef CGImageRef (*legacy_t)(CGDirectDisplayID);
    legacy_t f = (legacy_t)dlsym(RTLD_DEFAULT, "CGDisplayCreateImage");
    if (f) {
        CGImageRef img = f(did);
        if (img) return img;
    }
    return NULL;
}

static void draw_cursor_pointer(CGContextRef ctx, double x0, double y0) {
    CGContextSaveGState(ctx);
    CGMutablePathRef path = CGPathCreateMutable();
    CGPathMoveToPoint(path, NULL, x0, y0);
    CGPathAddLineToPoint(path, NULL, x0, y0 - 24.0);
    CGPathAddLineToPoint(path, NULL, x0 + 6.0, y0 - 18.0);
    CGPathAddLineToPoint(path, NULL, x0 + 11.0, y0 - 27.0);
    CGPathAddLineToPoint(path, NULL, x0 + 15.0, y0 - 25.0);
    CGPathAddLineToPoint(path, NULL, x0 + 10.0, y0 - 16.0);
    CGPathAddLineToPoint(path, NULL, x0 + 18.0, y0 - 16.0);
    CGPathCloseSubpath(path);

    // High contrast on E-Ink: pure white body with strong black outline
    CGContextSetGrayFillColor(ctx, 1.0, 1.0);
    CGContextAddPath(ctx, path);
    CGContextFillPath(ctx);

    CGContextSetGrayStrokeColor(ctx, 0.0, 1.0);
    CGContextSetLineWidth(ctx, 2.5);
    CGContextAddPath(ctx, path);
    CGContextStrokePath(ctx);

    // Pinpoint tip indicator (3x3 black square at pointer tip)
    CGContextSetGrayFillColor(ctx, 0.0, 1.0);
    CGContextFillRect(ctx, CGRectMake(x0 - 1.0, y0 - 1.0, 3.0, 3.0));

    CGPathRelease(path);
    CGContextRestoreGState(ctx);
}

// ---- Захоплення: кадр -> сірий 8-біт -> контраст -> хеш -> PNG (лише коли змінилось).
static void do_capture(CGDirectDisplayID did, NSString *path, int rot, int contrastPct, int force, int cropW, int cropH, int invert, int outW, int outH) {
    NSDate *t0 = [NSDate date];
    gLastRot = rot; gLastCropW = cropW; gLastCropH = cropH;
    CGImageRef img = grab_display(did);
    if (!img) { printf("ERROR capture null (Screen Recording permission?)\n"); fflush(stdout); return; }
    if (cropW > 0 && cropH > 0 && ((size_t)cropW < CGImageGetWidth(img) || (size_t)cropH < CGImageGetHeight(img))) {
        // Обрізка до viewport Kindle (верхній лівий кут), ще ДО повороту — кадр лишається 1:1 без масштабування.
        CGImageRef c = CGImageCreateWithImageInRect(img, CGRectMake(0, 0, cropW, cropH));
        if (c) { CGImageRelease(img); img = c; }
    }
    size_t sw = CGImageGetWidth(img), sh = CGImageGetHeight(img);
    BOOL turn = (rot == 90 || rot == 270);
    size_t w = turn ? sh : sw, h = turn ? sw : sh;          // кадр після повороту
    size_t ow = (outW > 0 && outH > 0) ? (size_t)outW : w;  // кадр після масштабування під viewport
    size_t oh = (outW > 0 && outH > 0) ? (size_t)outH : h;
    gRotW = w; gRotH = h; gOutW = ow; gOutH = oh;
    CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
    CGContextRef ctx = CGBitmapContextCreate(NULL, ow, oh, 8, ow, gray, (CGBitmapInfo)kCGImageAlphaNone);
    CGColorSpaceRelease(gray);
    if (!ctx) { CGImageRelease(img); printf("ERROR gray context\n"); fflush(stdout); return; }
    BOOL scaled = (ow != w || oh != h);
    CGContextSetInterpolationQuality(ctx, scaled ? kCGInterpolationHigh : kCGInterpolationNone);
    if (scaled) CGContextScaleCTM(ctx, (CGFloat)ow / (CGFloat)w, (CGFloat)oh / (CGFloat)h);
    if (rot == 90)  { CGContextTranslateCTM(ctx, (CGFloat)w, 0); CGContextRotateCTM(ctx, M_PI_2); }
    if (rot == 270) { CGContextTranslateCTM(ctx, 0, (CGFloat)h); CGContextRotateCTM(ctx, -M_PI_2); }
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)sw, (CGFloat)sh), img);
    CGImageRelease(img);

    if (gShowCursor) {
        CGPoint cur = CGPointZero;
        BOOL haveCur = NO;
        CGEventRef ev = CGEventCreate(NULL);
        if (ev) {
            cur = CGEventGetLocation(ev);
            CFRelease(ev);
            CGRect db = CGDisplayBounds(did);
            if (CGRectContainsPoint(db, cur)) {
                haveCur = YES;
            }
        }
        if (!haveCur && gHasLastCursor) {
            CGRect db = CGDisplayBounds(did);
            if (CGRectContainsPoint(db, gLastCursorPoint)) {
                cur = gLastCursorPoint;
                haveCur = YES;
            }
        }
        if (haveCur) {
            CGRect db = CGDisplayBounds(did);
            size_t pw = 0, ph = 0; pixel_size(did, &pw, &ph);
            double scale = pw ? db.size.width / (double)pw : 1.0;
            double xs = (cur.x - db.origin.x) / scale;
            double ys = (cur.y - db.origin.y) / scale;
            double qy = (double)sh - ys;
            draw_cursor_pointer(ctx, xs, qy);
        }
    }

    uint8_t *buf = (uint8_t *)CGBitmapContextGetData(ctx);
    size_t n = ow * oh;
    if (contrastPct != 100 || invert) {
        uint8_t lut[256];
        for (int i = 0; i < 256; i++) {
            double v = ((i / 255.0) - 0.5) * (contrastPct / 100.0) + 0.5;
            if (invert) v = 1.0 - v;
            lut[i] = (uint8_t)(v < 0 ? 0 : v > 1 ? 255 : v * 255.0 + 0.5);
        }
        for (size_t i = 0; i < n; i++) buf[i] = lut[buf[i]];
    }
    uint64_t hsh = 1469598103934665603ULL;
    for (size_t i = 0; i < n; i++) { hsh ^= buf[i]; hsh *= 1099511628211ULL; }
    int changed = (force || hsh != gLastHash) ? 1 : 0;
    if (changed) {
        gLastHash = hsh;
        CGImageRef out = CGBitmapContextCreateImage(ctx);
        NSString *tmp = [path stringByAppendingString:@".tmp"];
        CGImageDestinationRef dst = CGImageDestinationCreateWithURL(
            (__bridge CFURLRef)[NSURL fileURLWithPath:tmp], CFSTR("public.png"), 1, NULL);
        if (dst) {
            CGImageDestinationAddImage(dst, out, NULL);
            CGImageDestinationFinalize(dst);
            CFRelease(dst);
            rename(tmp.UTF8String, path.UTF8String);
        }
        CGImageRelease(out);
    }
    CGContextRelease(ctx);
    double ms = -[t0 timeIntervalSinceNow] * 1000.0;
    printf("FRAME %s %zu %zu %016llx %d %.0f\n", path.UTF8String, ow, oh, (unsigned long long)hsh, changed, ms);
    fflush(stdout);
}

static void print_info(void) {
    CGRect b = CGDisplayBounds(gDid);
    size_t pw = 0, ph = 0; pixel_size(gDid, &pw, &ph);
    printf("INFO %u %zu %zu %.0f %.0f %.0f %.0f\n", gDid, pw, ph,
           b.size.width, b.size.height, b.origin.x, b.origin.y);
    fflush(stdout);
}


// Створити (або перестворити) віртуальний дисплей потрібного піксельного розміру.
static BOOL create_display(unsigned int pxW, unsigned int pxH) {
    Class descCls = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class dispCls = NSClassFromString(@"CGVirtualDisplay");
    unsigned int gen = ++gGen;
    CGVirtualDisplayDescriptor *desc = [[descCls alloc] init];
    desc.queue = dispatch_queue_create("kindle.screen.vd", DISPATCH_QUEUE_SERIAL);
    desc.name = gName;
    desc.sizeInMillimeters = CGSizeMake(pxW / gPpi * 25.4, pxH / gPpi * 25.4);
    desc.maxPixelsWide = 4096; desc.maxPixelsHigh = 4096;
    desc.redPrimary = CGPointMake(0.640, 0.330); desc.greenPrimary = CGPointMake(0.300, 0.600);
    desc.bluePrimary = CGPointMake(0.150, 0.060); desc.whitePoint = CGPointMake(0.3127, 0.3290);
    // product ID від розміру: macOS кешує список режимів за vendor/product, інакше новий розмір не зʼявляється
    desc.productID = 0x1000 + ((pxW * 31 + pxH) & 0x0FFF); desc.vendorID = 0x4B1D; desc.serialNum = (uint32_t)(time(NULL) & 0x7FFFFFFF) + gen;
    desc.terminationHandler = ^(id a, id b) {
        if (gen != gGen || gResizing) { fprintf(stderr, "display gen %u terminated (ignored)\n", gen); return; }
        fprintf(stderr, "virtual display terminated\n"); exit(0);
    };
    CGVirtualDisplay *d = [[dispCls alloc] initWithDescriptor:desc];
    if (!d) { fprintf(stderr, "ERROR: initWithDescriptor\n"); return NO; }
    CGVirtualDisplaySettings *settings = [[gSetCls alloc] init];
    settings.hiDPI = gHiDPI;
    settings.modes = modes_for(pxW, pxH);
    if (![d applySettings:settings]) { fprintf(stderr, "ERROR: applySettings\n"); return NO; }
    gDisplay = d;
    gDid = d.displayID;
    for (int t = 0; t < 40; t++) {   // дочекатися, поки новий дисплей стане online і матиме режими
        CGDirectDisplayID on[16]; uint32_t n = 0; BOOL online = NO;
        CGGetOnlineDisplayList(16, on, &n);
        for (uint32_t i = 0; i < n; i++) if (on[i] == gDid) online = YES;
        CFArrayRef ms = CGDisplayCopyAllDisplayModes(gDid, NULL);
        CFIndex cnt = ms ? CFArrayGetCount(ms) : -1; if (ms) CFRelease(ms);
        if (t % 4 == 0 || (online && cnt > 0)) fprintf(stderr, "new display %u t=%dms online=%d modes=%ld mirror=%d\n", gDid, t * 250, online, (long)cnt, CGDisplayIsInMirrorSet(gDid));
        if (online && cnt > 0) break;
        usleep(250000);
    }
    arrange_extended(gDid, gPreMain);
    BOOL sw = select_mode(gDid, pxW, pxH);
    // Перемикання під час перехідного стану може відкотитись до дефолтного режиму — перевіряємо і повторюємо.
    for (int t = 0; t < 24; t++) {
        size_t pw = 0, ph = 0; pixel_size(gDid, &pw, &ph);
        if (pw == pxW && ph == pxH) { sw = YES; break; }
        sw = NO;
        usleep(250000);
        select_mode(gDid, pxW, pxH);
        fprintf(stderr, "re-select t=%d: was %zux%zu want %ux%u\n", t, pw, ph, pxW, pxH);
    }
    fprintf(stderr, "display gen %u id %u %ux%u mode selected=%d\n", gen, gDid, pxW, pxH, sw);
    gLastHash = 0;
    return sw;
}


// ---- Тач з Kindle: координати кадру (після crop+rot) -> глобальна точка екрана -> CGEvent.
// Потребує дозволу Accessibility для процесу, що запускає kindle_vd (інакше події тихо ігноруються).
static void frame_geometry(size_t *sw, size_t *sh, double *scale, CGRect *bounds) {
    size_t pw = 0, ph = 0; pixel_size(gDid, &pw, &ph);
    *sw = (gLastCropW > 0 && (size_t)gLastCropW < pw) ? (size_t)gLastCropW : pw;
    *sh = (gLastCropH > 0 && (size_t)gLastCropH < ph) ? (size_t)gLastCropH : ph;
    *bounds = CGDisplayBounds(gDid);
    *scale = pw ? bounds->size.width / (double)pw : 1.0;   // пункти на піксель (0.5 для HiDPI)
}

static CGPoint frame_to_global(double fx, double fy) {
    size_t sw, sh; double scale; CGRect b; frame_geometry(&sw, &sh, &scale, &b);
    if (gOutW && gOutH && gRotW && gRotH) { fx *= (double)gRotW / gOutW; fy *= (double)gRotH / gOutH; }  // зняти масштаб
    double xs, ys;                                   // піксель дисплея (до повороту)
    if (gLastRot == 90)       { xs = (double)sw - fy; ys = fx; }
    else if (gLastRot == 270) { xs = fy; ys = (double)sh - fx; }
    else                      { xs = fx; ys = fy; }
    double px = b.origin.x + xs * scale;
    double py = b.origin.y + ys * scale;
    if (px < b.origin.x) px = b.origin.x;
    if (px > CGRectGetMaxX(b) - 1.0) px = CGRectGetMaxX(b) - 1.0;
    if (py < b.origin.y) py = b.origin.y;
    if (py > CGRectGetMaxY(b) - 1.0) py = CGRectGetMaxY(b) - 1.0;
    return CGPointMake(px, py);
}

static void frame_delta_to_points(double dfx, double dfy, double *dxPt, double *dyPt) {
    size_t sw, sh; double scale; CGRect b; frame_geometry(&sw, &sh, &scale, &b);
    if (gOutW && gOutH && gRotW && gRotH) { dfx *= (double)gRotW / gOutW; dfy *= (double)gRotH / gOutH; }
    double dxs, dys;
    if (gLastRot == 90)       { dxs = -dfy; dys = dfx; }
    else if (gLastRot == 270) { dxs = dfy;  dys = -dfx; }
    else                      { dxs = dfx;  dys = dfy; }
    *dxPt = dxs * scale; *dyPt = dys * scale;
}

static void post_mouse(CGEventType type, CGPoint p, CGMouseButton btn, int clickState) {
    CGWarpMouseCursorPosition(p);
    CGEventRef e = CGEventCreateMouseEvent(NULL, type, p, btn);
    if (clickState > 0) CGEventSetIntegerValueField(e, kCGMouseEventClickState, clickState);
    CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
}

static void activate_window_at_point(CGPoint p) {
    CFArrayRef winList = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    if (!winList) return;
    for (NSDictionary *w in (__bridge NSArray *)winList) {
        if ([w[(__bridge NSString *)kCGWindowLayer] intValue] != 0) continue;
        NSDictionary *b = w[(__bridge NSString *)kCGWindowBounds];
        CGRect r = CGRectMake([b[@"X"] doubleValue], [b[@"Y"] doubleValue], [b[@"Width"] doubleValue], [b[@"Height"] doubleValue]);
        if (CGRectContainsPoint(r, p)) {
            pid_t pid = [w[(__bridge NSString *)kCGWindowOwnerPID] intValue];
            NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
            if (app && app.activationPolicy == NSApplicationActivationPolicyRegular) {
                gLastActiveKindlePid = pid;
                [app activateWithOptions:NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps];
            }
            break;
        }
    }
    CFRelease(winList);
}

static void handle_touch(const char *a, BOOL replyOnStdout) {
    char kind[16] = {0}; double x = 0, y = 0, a1 = 0, a2 = 0;
    int k = sscanf(a, "%15s %lf %lf %lf %lf", kind, &x, &y, &a1, &a2);
    if (k < 1) {
        if (replyOnStdout) { printf("ERROR touch args\n"); fflush(stdout); }
        return;
    }

    if (!strcmp(kind, "warp_center")) {
        CGRect b = CGDisplayBounds(gDid);
        CGPoint cur = CGPointMake(b.origin.x + b.size.width / 2.0, b.origin.y + b.size.height / 2.0);
        CGWarpMouseCursorPosition(cur);
        post_mouse(kCGEventMouseMoved, cur, kCGMouseButtonLeft, 0);
        if (replyOnStdout) { printf("TOUCHED warp_center %.1f %.1f\n", cur.x, cur.y); fflush(stdout); }
        return;
    }
    if (!strcmp(kind, "rel_move") || !strcmp(kind, "track_move")) {
        CGEventRef e = CGEventCreate(NULL);
        CGPoint cur = CGEventGetLocation(e);
        CFRelease(e);
        double dxPt = 0, dyPt = 0;
        frame_delta_to_points(x, y, &dxPt, &dyPt);
        CGPoint next = CGPointMake(cur.x + dxPt, cur.y + dyPt);
        post_mouse(kCGEventMouseMoved, next, kCGMouseButtonLeft, 0);
        if (replyOnStdout) { printf("TOUCHED rel_move %.1f %.1f\n", next.x, next.y); fflush(stdout); }
        return;
    }
    if (!strcmp(kind, "rel_drag") || !strcmp(kind, "track_drag")) {
        CGEventRef e = CGEventCreate(NULL);
        CGPoint cur = CGEventGetLocation(e);
        CFRelease(e);
        double dxPt = 0, dyPt = 0;
        frame_delta_to_points(x, y, &dxPt, &dyPt);
        CGPoint next = CGPointMake(cur.x + dxPt, cur.y + dyPt);
        post_mouse(kCGEventLeftMouseDragged, next, kCGMouseButtonLeft, 1);
        if (replyOnStdout) { printf("TOUCHED rel_drag %.1f %.1f\n", next.x, next.y); fflush(stdout); }
        return;
    }
    if (!strcmp(kind, "click_cur") || !strcmp(kind, "track_click")) {
        CGEventRef e = CGEventCreate(NULL);
        CGPoint cur = CGEventGetLocation(e);
        CFRelease(e);
        int count = (k >= 2 && x >= 1) ? (int)x : 1;
        for (int i = 1; i <= count; i++) {
            post_mouse(kCGEventLeftMouseDown, cur, kCGMouseButtonLeft, i); usleep(3000);
            post_mouse(kCGEventLeftMouseUp, cur, kCGMouseButtonLeft, i);   if (i < count) usleep(3000);
        }
        if (replyOnStdout) { printf("TOUCHED click_cur %d\n", count); fflush(stdout); }
        return;
    }
    if (!strcmp(kind, "rclick_cur") || !strcmp(kind, "track_rclick")) {
        CGEventRef e = CGEventCreate(NULL);
        CGPoint cur = CGEventGetLocation(e);
        CFRelease(e);
        post_mouse(kCGEventRightMouseDown, cur, kCGMouseButtonRight, 1); usleep(3000);
        post_mouse(kCGEventRightMouseUp, cur, kCGMouseButtonRight, 1);
        if (replyOnStdout) { printf("TOUCHED rclick_cur\n"); fflush(stdout); }
        return;
    }
    if (!strcmp(kind, "mclick_cur") || !strcmp(kind, "track_mclick")) {
        CGEventRef e = CGEventCreate(NULL);
        CGPoint cur = CGEventGetLocation(e);
        CFRelease(e);
        post_mouse(kCGEventOtherMouseDown, cur, kCGMouseButtonCenter, 1); usleep(3000);
        post_mouse(kCGEventOtherMouseUp, cur, kCGMouseButtonCenter, 1);
        if (replyOnStdout) { printf("TOUCHED mclick_cur\n"); fflush(stdout); }
        return;
    }
    if (!strcmp(kind, "mouse_down")) {
        CGEventRef e = CGEventCreate(NULL);
        CGPoint cur = CGEventGetLocation(e);
        CFRelease(e);
        if (k >= 3 && (x > 0 || y > 0)) {
            cur = frame_to_global(x, y);
        }
        post_mouse(kCGEventLeftMouseDown, cur, kCGMouseButtonLeft, 1);
        if (replyOnStdout) { printf("TOUCHED mouse_down\n"); fflush(stdout); }
        return;
    }
    if (!strcmp(kind, "mouse_up")) {
        CGEventRef e = CGEventCreate(NULL);
        CGPoint cur = CGEventGetLocation(e);
        CFRelease(e);
        if (k >= 3 && (x > 0 || y > 0)) {
            cur = frame_to_global(x, y);
        }
        post_mouse(kCGEventLeftMouseUp, cur, kCGMouseButtonLeft, 1);
        if (replyOnStdout) { printf("TOUCHED mouse_up\n"); fflush(stdout); }
        return;
    }

    if (k < 3) {
        if (replyOnStdout) { printf("ERROR touch args\n"); fflush(stdout); }
        return;
    }
    CGPoint p = frame_to_global(x, y);
    gLastCursorPoint = p; gHasLastCursor = YES;
    if (!strcmp(kind, "move")) {
        post_mouse(kCGEventMouseMoved, p, kCGMouseButtonLeft, 0);
    } else if (!strcmp(kind, "click") || !strcmp(kind, "tap")) {
        activate_window_at_point(p);
        int count = (k >= 4 && a1 >= 1) ? (int)a1 : 1;
        post_mouse(kCGEventMouseMoved, p, kCGMouseButtonLeft, 0); usleep(10000);
        for (int i = 1; i <= count; i++) {
            post_mouse(kCGEventLeftMouseDown, p, kCGMouseButtonLeft, i); usleep(25000);
            post_mouse(kCGEventLeftMouseUp, p, kCGMouseButtonLeft, i);   usleep(25000);
        }
    } else if (!strcmp(kind, "rclick") || !strcmp(kind, "press")) {
        post_mouse(kCGEventMouseMoved, p, kCGMouseButtonLeft, 0); usleep(10000);
        post_mouse(kCGEventRightMouseDown, p, kCGMouseButtonRight, 1); usleep(25000);
        post_mouse(kCGEventRightMouseUp, p, kCGMouseButtonRight, 1);
    } else if (!strcmp(kind, "mclick")) {
        post_mouse(kCGEventMouseMoved, p, kCGMouseButtonCenter, 0); usleep(10000);
        post_mouse(kCGEventOtherMouseDown, p, kCGMouseButtonCenter, 1); usleep(25000);
        post_mouse(kCGEventOtherMouseUp, p, kCGMouseButtonCenter, 1);
    } else if (!strcmp(kind, "scroll")) {
        if (x == 0 && y == 0) {
            CGEventRef evCur = CGEventCreate(NULL);
            p = CGEventGetLocation(evCur);
            CFRelease(evCur);
        } else {
            CGWarpMouseCursorPosition(p);
            post_mouse(kCGEventMouseMoved, p, kCGMouseButtonLeft, 0);
        }
        double dxPt = 0, dyPt = 0;
        frame_delta_to_points(a1, a2, &dxPt, &dyPt);
        int32_t scrollY = (int32_t)lround(dyPt);
        int32_t scrollX = (int32_t)lround(dxPt);
        if (scrollY == 0 && scrollX == 0) {
            scrollY = (dyPt > 0) ? 1 : ((dyPt < 0) ? -1 : 0);
            scrollX = (dxPt > 0) ? 1 : ((dxPt < 0) ? -1 : 0);
        }
        CGEventRef e = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2, scrollY, scrollX);
        CGEventSetLocation(e, p);
        CGEventSetIntegerValueField(e, kCGScrollWheelEventPointDeltaAxis1, (int64_t)scrollY);
        CGEventSetIntegerValueField(e, kCGScrollWheelEventPointDeltaAxis2, (int64_t)scrollX);
        CGEventPost(kCGHIDEventTap, e);
        CFRelease(e);
    } else if (!strcmp(kind, "drag")) {
        CGPoint q = frame_to_global(a1, a2);
        post_mouse(kCGEventMouseMoved, p, kCGMouseButtonLeft, 0); usleep(15000);
        post_mouse(kCGEventLeftMouseDown, p, kCGMouseButtonLeft, 1); usleep(30000);
        for (int i = 1; i <= 10; i++) {
            CGPoint m = CGPointMake(p.x + (q.x - p.x) * i / 10.0, p.y + (q.y - p.y) * i / 10.0);
            post_mouse(kCGEventLeftMouseDragged, m, kCGMouseButtonLeft, 1); usleep(5000);
        }
        post_mouse(kCGEventLeftMouseUp, q, kCGMouseButtonLeft, 1);
    } else if (!strcmp(kind, "tap2") || !strcmp(kind, "click2") || !strcmp(kind, "dbl")) {
        activate_window_at_point(p);
        post_mouse(kCGEventMouseMoved, p, kCGMouseButtonLeft, 0); usleep(10000);
        for (int i = 1; i <= 2; i++) {
            post_mouse(kCGEventLeftMouseDown, p, kCGMouseButtonLeft, i); usleep(25000);
            post_mouse(kCGEventLeftMouseUp, p, kCGMouseButtonLeft, i);   usleep(25000);
        }
    } else {
        if (replyOnStdout) { printf("ERROR touch kind\n"); fflush(stdout); }
        return;
    }
    if (replyOnStdout) { printf("TOUCHED %s %.1f %.1f\n", kind, p.x, p.y); fflush(stdout); }
}

static void post_key(CGKeyCode code);
static void post_key_combo(CGKeyCode code, CGEventFlags flags);
static int key_code(const char *name);
static BOOL execute_key_action(const char *name);

static void trigger_mission_control(void) {
    NSURL *url = [NSURL fileURLWithPath:@"/System/Applications/Mission Control.app"];
    [[NSWorkspace sharedWorkspace] openURL:url];
}

static CGRect safe_kindle_screen_bounds(void) {
    if (gDid != 0) {
        CGRect b = CGDisplayBounds(gDid);
        if (!CGRectIsNull(b) && !CGRectIsEmpty(b) && !CGRectIsInfinite(b) &&
            b.size.width >= 200.0 && b.size.height >= 200.0) {
            return b;
        }
    }
    CGRect mb = CGDisplayBounds(CGMainDisplayID());
    if (CGRectIsNull(mb) || CGRectIsEmpty(mb) || CGRectIsInfinite(mb)) {
        mb = CGRectMake(0, 0, 1440, 900);
    }
    return CGRectMake(CGRectGetMaxX(mb), 0, 618, 824);
}

static AXUIElementRef create_app_elem(pid_t pid) {
    AXUIElementRef appElem = AXUIElementCreateApplication(pid);
    if (appElem) {
        AXUIElementSetMessagingTimeout(appElem, 0.25f);
    }
    return appElem;
}

static BOOL is_window_on_kindle(CGPoint pt, CGSize sz, CGRect kb) {
    CGPoint center = CGPointMake(pt.x + sz.width * 0.5, pt.y + sz.height * 0.5);
    if (CGRectContainsPoint(kb, center)) return YES;
    CGRect winRect = CGRectMake(pt.x, pt.y, sz.width, sz.height);
    CGRect inter = CGRectIntersection(winRect, kb);
    return (!CGRectIsNull(inter) && (inter.size.width * inter.size.height > 20000.0));
}

static void type_text(NSString *text);

static CGFloat gCurrentWinH = 0;

static AXUIElementRef find_best_window(AXUIElementRef appElem) {
    AXUIElementRef win = NULL;
    // 1. Try kAXMainWindowAttribute
    if (AXUIElementCopyAttributeValue(appElem, kAXMainWindowAttribute, (CFTypeRef *)&win) == kAXErrorSuccess && win) {
        AXValueRef szVal = NULL;
        CGSize sz = CGSizeZero;
        if (AXUIElementCopyAttributeValue(win, kAXSizeAttribute, (CFTypeRef *)&szVal) == kAXErrorSuccess && szVal) {
            AXValueGetValue(szVal, kAXValueTypeCGSize, &sz);
            CFRelease(szVal);
            if (sz.width > 120 && sz.height > 120) return win;
        }
        CFRelease(win);
        win = NULL;
    }
    // 2. Try kAXFocusedWindowAttribute
    if (AXUIElementCopyAttributeValue(appElem, kAXFocusedWindowAttribute, (CFTypeRef *)&win) == kAXErrorSuccess && win) {
        AXValueRef szVal = NULL;
        CGSize sz = CGSizeZero;
        if (AXUIElementCopyAttributeValue(win, kAXSizeAttribute, (CFTypeRef *)&szVal) == kAXErrorSuccess && szVal) {
            AXValueGetValue(szVal, kAXValueTypeCGSize, &sz);
            CFRelease(szVal);
            if (sz.width > 120 && sz.height > 120) return win;
        }
        CFRelease(win);
        win = NULL;
    }
    // 3. Search in kAXWindowsAttribute
    CFArrayRef winList = NULL;
    AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute, (CFTypeRef *)&winList);
    if (winList) {
        CFIndex count = CFArrayGetCount(winList);
        for (CFIndex i = 0; i < count; i++) {
            AXUIElementRef w = (AXUIElementRef)CFArrayGetValueAtIndex(winList, i);
            AXValueRef szVal = NULL;
            CGSize sz = CGSizeZero;
            if (AXUIElementCopyAttributeValue(w, kAXSizeAttribute, (CFTypeRef *)&szVal) == kAXErrorSuccess && szVal) {
                AXValueGetValue(szVal, kAXValueTypeCGSize, &sz);
                CFRelease(szVal);
                if (sz.width > 150 && sz.height > 150) {
                    CFRetain(w);
                    CFRelease(winList);
                    return w;
                }
            }
        }
        CFRelease(winList);
    }
    // 4. Search in kAXChildrenAttribute (for Qt apps like Telegram, qBittorrent, etc.)
    CFArrayRef childList = NULL;
    if (AXUIElementCopyAttributeValue(appElem, kAXChildrenAttribute, (CFTypeRef *)&childList) == kAXErrorSuccess && childList) {
        CFIndex count = CFArrayGetCount(childList);
        for (CFIndex i = 0; i < count; i++) {
            AXUIElementRef c = (AXUIElementRef)CFArrayGetValueAtIndex(childList, i);
            CFTypeRef roleVal = NULL;
            if (AXUIElementCopyAttributeValue(c, kAXRoleAttribute, &roleVal) == kAXErrorSuccess && roleVal) {
                BOOL isWin = [(__bridge NSString *)roleVal isEqualToString:(__bridge NSString *)kAXWindowRole];
                CFRelease(roleVal);
                if (isWin) {
                    AXValueRef szVal = NULL;
                    CGSize sz = CGSizeZero;
                    if (AXUIElementCopyAttributeValue(c, kAXSizeAttribute, (CFTypeRef *)&szVal) == kAXErrorSuccess && szVal) {
                        AXValueGetValue(szVal, kAXValueTypeCGSize, &sz);
                        CFRelease(szVal);
                        if (sz.width > 120 && sz.height > 120) {
                            CFRetain(c);
                            CFRelease(childList);
                            return c;
                        }
                    }
                }
            }
        }
        CFRelease(childList);
    }
    return NULL;
}

static void ensure_window_movable(AXUIElementRef win) {
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(win, (CFStringRef)@"AXFullScreen", &val) == kAXErrorSuccess && val) {
        if (CFGetTypeID(val) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)val)) {
            AXUIElementSetAttributeValue(win, (CFStringRef)@"AXFullScreen", kCFBooleanFalse);
            usleep(600000);
        }
        CFRelease(val);
    }
    val = NULL;
    if (AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute, &val) == kAXErrorSuccess && val) {
        if (CFGetTypeID(val) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)val)) {
            AXUIElementSetAttributeValue(win, kAXMinimizedAttribute, kCFBooleanFalse);
            usleep(100000);
        }
        CFRelease(val);
    }
}

static NSArray<NSDictionary *> *list_gui_apps(void) {
    NSMutableArray *res = [NSMutableArray array];
    CGRect kb = safe_kindle_screen_bounds();
    NSArray<NSRunningApplication *> *apps = [[NSWorkspace sharedWorkspace] runningApplications];
    for (NSRunningApplication *app in apps) {
        if (app.activationPolicy != NSApplicationActivationPolicyRegular) continue;
        NSString *name = app.localizedName;
        if (!name || name.length == 0) continue;
        
        AXUIElementRef appElem = create_app_elem(app.processIdentifier);
        AXUIElementRef win = find_best_window(appElem);
        BOOL onKindle = NO;
        if (win) {
            AXValueRef posVal = NULL;
            AXValueRef szVal = NULL;
            CGPoint pt = CGPointZero;
            CGSize sz = CGSizeZero;
            if (AXUIElementCopyAttributeValue(win, kAXPositionAttribute, (CFTypeRef *)&posVal) == kAXErrorSuccess && posVal) {
                AXValueGetValue(posVal, kAXValueTypeCGPoint, &pt);
                CFRelease(posVal);
            }
            if (AXUIElementCopyAttributeValue(win, kAXSizeAttribute, (CFTypeRef *)&szVal) == kAXErrorSuccess && szVal) {
                AXValueGetValue(szVal, kAXValueTypeCGSize, &sz);
                CFRelease(szVal);
            }
            if (is_window_on_kindle(pt, sz, kb)) {
                onKindle = YES;
            }
            CFRelease(win);
        }
        CFRelease(appElem);
        
        [res addObject:@{
            @"name": name,
            @"bundle": app.bundleIdentifier ?: @"",
            @"pid": @(app.processIdentifier),
            @"active": @(app.isActive),
            @"on_kindle": @(onKindle)
        }];
    }
    // Pin Blender if installed at /Applications/Blender.app
    BOOL hasBlender = NO;
    for (NSDictionary *d in res) {
        if ([d[@"name"] isEqualToString:@"Blender"]) { hasBlender = YES; break; }
    }
    if (!hasBlender && [[NSFileManager defaultManager] fileExistsAtPath:@"/Applications/Blender.app"]) {
        [res addObject:@{
            @"name": @"Blender",
            @"bundle": @"org.blenderfoundation.blender",
            @"pid": @0,
            @"active": @NO,
            @"on_kindle": @NO
        }];
    }
    [res sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        // Keep Blender near top if present
        if ([a[@"name"] isEqualToString:@"Blender"]) return NSOrderedAscending;
        if ([b[@"name"] isEqualToString:@"Blender"]) return NSOrderedDescending;
        return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
    }];
    return res;
}

static NSRunningApplication *app_on_kindle_or_front(void) {
    CGRect kb = safe_kindle_screen_bounds();
    NSRunningApplication *frontApp = [[NSWorkspace sharedWorkspace] frontmostApplication];
    if (frontApp) {
        AXUIElementRef appElem = create_app_elem(frontApp.processIdentifier);
        AXUIElementRef win = find_best_window(appElem);
        if (win) {
            AXValueRef posVal = NULL;
            AXValueRef szVal = NULL;
            CGPoint pt = CGPointZero;
            CGSize sz = CGSizeZero;
            if (AXUIElementCopyAttributeValue(win, kAXPositionAttribute, (CFTypeRef *)&posVal) == kAXErrorSuccess && posVal) {
                AXValueGetValue(posVal, kAXValueTypeCGPoint, &pt);
                CFRelease(posVal);
            }
            if (AXUIElementCopyAttributeValue(win, kAXSizeAttribute, (CFTypeRef *)&szVal) == kAXErrorSuccess && szVal) {
                AXValueGetValue(szVal, kAXValueTypeCGSize, &sz);
                CFRelease(szVal);
            }
            if (is_window_on_kindle(pt, sz, kb)) {
                CFRelease(win); CFRelease(appElem);
                return frontApp;
            }
            CFRelease(win);
        }
        CFRelease(appElem);
    }
    NSArray<NSRunningApplication *> *apps = [[NSWorkspace sharedWorkspace] runningApplications];
    for (NSRunningApplication *app in apps) {
        if (app.activationPolicy != NSApplicationActivationPolicyRegular) continue;
        AXUIElementRef appElem = create_app_elem(app.processIdentifier);
        AXUIElementRef win = find_best_window(appElem);
        if (win) {
            AXValueRef posVal = NULL;
            AXValueRef szVal = NULL;
            CGPoint pt = CGPointZero;
            CGSize sz = CGSizeZero;
            if (AXUIElementCopyAttributeValue(win, kAXPositionAttribute, (CFTypeRef *)&posVal) == kAXErrorSuccess && posVal) {
                AXValueGetValue(posVal, kAXValueTypeCGPoint, &pt);
                CFRelease(posVal);
            }
            if (AXUIElementCopyAttributeValue(win, kAXSizeAttribute, (CFTypeRef *)&szVal) == kAXErrorSuccess && szVal) {
                AXValueGetValue(szVal, kAXValueTypeCGSize, &sz);
                CFRelease(szVal);
            }
            if (is_window_on_kindle(pt, sz, kb)) {
                CFRelease(win); CFRelease(appElem);
                return app;
            }
            CFRelease(win);
        }
        CFRelease(appElem);
    }
    return frontApp;
}

static int gActualWinBottomPx = 0;

static BOOL fit_front_window(CGFloat winH) {
    if (winH > 0) gCurrentWinH = winH;
    CGRect kb = safe_kindle_screen_bounds();
    CGFloat topY = 30.0;
    CGFloat maxAvailH = kb.size.height - topY;
    if (maxAvailH < 150.0) maxAvailH = 150.0;
    CGFloat targetH = (gCurrentWinH > 0) ? gCurrentWinH : maxAvailH;
    if (targetH > maxAvailH) targetH = maxAvailH;
    if (targetH < 150.0) targetH = 150.0;

    void (^apply_window_fit)(AXUIElementRef, NSRunningApplication *, AXUIElementRef) = ^(AXUIElementRef targetWin, NSRunningApplication *app, AXUIElementRef appElem) {
        ensure_window_movable(targetWin);
        CGSize newSz = CGSizeMake(kb.size.width, targetH);
        AXValueRef sVal = AXValueCreate(kAXValueTypeCGSize, &newSz);
        AXUIElementSetAttributeValue(targetWin, kAXSizeAttribute, sVal);

        CGPoint newPt = CGPointMake(kb.origin.x, kb.origin.y + topY);
        AXValueRef pVal = AXValueCreate(kAXValueTypeCGPoint, &newPt);
        AXUIElementSetAttributeValue(targetWin, kAXPositionAttribute, pVal);
        AXUIElementSetAttributeValue(targetWin, kAXSizeAttribute, sVal);
        CFRelease(pVal);
        CFRelease(sVal);

        // Measure actual size and position allowed by WindowServer
        AXValueRef actSzVal = NULL;
        CGSize actSz = newSz;
        if (AXUIElementCopyAttributeValue(targetWin, kAXSizeAttribute, (CFTypeRef *)&actSzVal) == kAXErrorSuccess && actSzVal) {
            AXValueGetValue(actSzVal, kAXValueTypeCGSize, &actSz);
            CFRelease(actSzVal);
        }
        AXValueRef actPtVal = NULL;
        CGPoint actPt = newPt;
        if (AXUIElementCopyAttributeValue(targetWin, kAXPositionAttribute, (CFTypeRef *)&actPtVal) == kAXErrorSuccess && actPtVal) {
            AXValueGetValue(actPtVal, kAXValueTypeCGPoint, &actPt);
            CFRelease(actPtVal);
        }
        CGFloat relBotPt = (actPt.y - kb.origin.y) + actSz.height;
        gActualWinBottomPx = (int)round(relBotPt * 2.0);

        if (appElem) {
            AXUIElementSetAttributeValue(appElem, (CFStringRef)kAXFrontmostAttribute, kCFBooleanTrue);
        }
        if (app) {
            [app activateWithOptions:NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps];
        }
        AXUIElementSetAttributeValue(targetWin, kAXMainAttribute, kCFBooleanTrue);
        AXUIElementPerformAction(targetWin, kAXRaiseAction);
    };

    // 1. Direct discovery of windows on the Kindle display
    CFArrayRef winList = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    BOOL fitted = NO;
    if (winList) {
        for (NSDictionary *w in (__bridge NSArray *)winList) {
            int layer = [w[(__bridge NSString *)kCGWindowLayer] intValue];
            if (layer != 0) continue;
            NSDictionary *b = w[(__bridge NSString *)kCGWindowBounds];
            CGFloat x = [b[@"X"] doubleValue];
            CGFloat y = [b[@"Y"] doubleValue];
            CGFloat width = [b[@"Width"] doubleValue];
            CGFloat height = [b[@"Height"] doubleValue];
            CGRect r = CGRectMake(x, y, width, height);
            CGRect inter = CGRectIntersection(r, kb);
            if (!CGRectIsNull(inter) && (inter.size.width * inter.size.height > 10000.0)) {
                int pid = [w[(__bridge NSString *)kCGWindowOwnerPID] intValue];
                NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
                if (app && app.activationPolicy == NSApplicationActivationPolicyRegular) {
                    AXUIElementRef appElem = create_app_elem(pid);
                    if (appElem) {
                        AXUIElementRef bestWin = find_best_window(appElem);
                        if (bestWin) {
                            apply_window_fit(bestWin, app, appElem);
                            CFRelease(bestWin);
                            fitted = YES;
                        } else {
                            CFArrayRef appWins = NULL;
                            AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute, (CFTypeRef *)&appWins);
                            if (appWins) {
                                for (CFIndex i = 0; i < CFArrayGetCount(appWins); i++) {
                                    AXUIElementRef targetWin = (AXUIElementRef)CFArrayGetValueAtIndex(appWins, i);
                                    AXValueRef posVal = NULL;
                                    CGPoint pt = CGPointZero;
                                    if (AXUIElementCopyAttributeValue(targetWin, kAXPositionAttribute, (CFTypeRef *)&posVal) == kAXErrorSuccess && posVal) {
                                        AXValueGetValue(posVal, kAXValueTypeCGPoint, &pt);
                                        CFRelease(posVal);
                                        if (pt.x >= kb.origin.x - 20.0 && pt.x < CGRectGetMaxX(kb)) {
                                            apply_window_fit(targetWin, app, appElem);
                                            fitted = YES;
                                            break;
                                        }
                                    }
                                }
                                CFRelease(appWins);
                            }
                        }
                        CFRelease(appElem);
                        if (fitted) break;
                    }
                }
            }
        }
        CFRelease(winList);
    }

    // 2. Fallback: app_on_kindle_or_front if no window intersected
    if (!fitted) {
        NSRunningApplication *app = app_on_kindle_or_front();
        if (app) {
            AXUIElementRef appElem = create_app_elem(app.processIdentifier);
            AXUIElementRef win = find_best_window(appElem);
            if (win) {
                apply_window_fit(win, app, appElem);
                CFRelease(win);
                fitted = YES;
            }
            CFRelease(appElem);
        }
    }

    gLastHash = 0;
    return fitted;
}

static BOOL move_app_to_kindle(NSString *nameOrBundle, CGFloat winH) {
    if (winH > 0) gCurrentWinH = winH;
    CGRect kb = safe_kindle_screen_bounds();
    CGFloat topY = 30.0;
    CGFloat maxAvailH = kb.size.height - topY;
    if (maxAvailH < 150.0) maxAvailH = 150.0;
    CGFloat targetH = (gCurrentWinH > 0) ? gCurrentWinH : maxAvailH;
    if (targetH > maxAvailH) targetH = maxAvailH;
    if (targetH < 150.0) targetH = 150.0;

    NSArray<NSRunningApplication *> *apps = [[NSWorkspace sharedWorkspace] runningApplications];
    NSRunningApplication *targetApp = nil;
    for (NSRunningApplication *app in apps) {
        if (app.activationPolicy != NSApplicationActivationPolicyRegular) continue;
        if ([app.localizedName caseInsensitiveCompare:nameOrBundle] == NSOrderedSame ||
            [app.bundleIdentifier caseInsensitiveCompare:nameOrBundle] == NSOrderedSame ||
            [app.localizedName localizedCaseInsensitiveContainsString:nameOrBundle]) {
            targetApp = app;
            break;
        }
    }

    // Auto-launch if not running (e.g. Blender)
    if (!targetApp) {
        NSArray *dirs = @[@"/Applications", @"/Applications/Utilities", @"/System/Applications", @"/System/Applications/Utilities"];
        NSURL *launchUrl = nil;
        for (NSString *d in dirs) {
            NSString *full = [d stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.app", nameOrBundle]];
            if ([[NSFileManager defaultManager] fileExistsAtPath:full]) {
                launchUrl = [NSURL fileURLWithPath:full];
                break;
            }
        }
        if (launchUrl) {
            [[NSWorkspace sharedWorkspace] openApplicationAtURL:launchUrl configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:nil];
            for (int retry = 0; retry < 15; retry++) {
                usleep(100000);
                for (NSRunningApplication *app in [[NSWorkspace sharedWorkspace] runningApplications]) {
                    if (app.activationPolicy != NSApplicationActivationPolicyRegular) continue;
                    if ([app.localizedName caseInsensitiveCompare:nameOrBundle] == NSOrderedSame ||
                        [app.bundleIdentifier caseInsensitiveCompare:nameOrBundle] == NSOrderedSame ||
                        [app.localizedName localizedCaseInsensitiveContainsString:nameOrBundle]) {
                        targetApp = app;
                        break;
                    }
                }
                if (targetApp) break;
            }
        }
    }

    if (!targetApp) return NO;

    if (targetApp.isHidden) [targetApp unhide];
    [targetApp activateWithOptions:NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps];
    usleep(60000);

    AXUIElementRef appElem = create_app_elem(targetApp.processIdentifier);
    AXUIElementRef win = find_best_window(appElem);
    if (!win && targetApp.bundleURL) {
        [[NSWorkspace sharedWorkspace] openApplicationAtURL:targetApp.bundleURL configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:nil];
        usleep(150000);
        win = find_best_window(appElem);
    }
    if (win) {
        ensure_window_movable(win);
        CGSize sz = CGSizeMake(kb.size.width, targetH);
        AXValueRef sizeVal = AXValueCreate(kAXValueTypeCGSize, &sz);
        AXUIElementSetAttributeValue(win, kAXSizeAttribute, sizeVal);

        CGPoint pt = CGPointMake(kb.origin.x, kb.origin.y + topY);
        AXValueRef posVal = AXValueCreate(kAXValueTypeCGPoint, &pt);
        AXUIElementSetAttributeValue(win, kAXPositionAttribute, posVal);
        AXUIElementSetAttributeValue(win, kAXSizeAttribute, sizeVal);
        CFRelease(posVal);
        CFRelease(sizeVal);

        // Measure actual size and position allowed by WindowServer
        AXValueRef actSzVal = NULL;
        CGSize actSz = sz;
        if (AXUIElementCopyAttributeValue(win, kAXSizeAttribute, (CFTypeRef *)&actSzVal) == kAXErrorSuccess && actSzVal) {
            AXValueGetValue(actSzVal, kAXValueTypeCGSize, &actSz);
            CFRelease(actSzVal);
        }
        AXValueRef actPtVal = NULL;
        CGPoint actPt = pt;
        if (AXUIElementCopyAttributeValue(win, kAXPositionAttribute, (CFTypeRef *)&actPtVal) == kAXErrorSuccess && actPtVal) {
            AXValueGetValue(actPtVal, kAXValueTypeCGPoint, &actPt);
            CFRelease(actPtVal);
        }
        CGFloat relBotPt = (actPt.y - kb.origin.y) + actSz.height;
        gActualWinBottomPx = (int)round(relBotPt * 2.0);

        CFRelease(win);
        CFRelease(appElem);
        gLastHash = 0;
        return YES;
    }
    CFRelease(appElem);
    return YES;
}

static BOOL move_front_to_mac(void) {
    NSRunningApplication *app = app_on_kindle_or_front();
    if (!app) return NO;
    AXUIElementRef appElem = create_app_elem(app.processIdentifier);
    AXUIElementRef win = find_best_window(appElem);
    if (win) {
        ensure_window_movable(win);
        CGRect mb = CGDisplayBounds(CGMainDisplayID());
        CGFloat targetW = (mb.size.width > 1300) ? 1200.0 : (mb.size.width - 100);
        CGFloat targetH = (mb.size.height > 900) ? 800.0 : (mb.size.height - 100);
        CGPoint pt = CGPointMake(mb.origin.x + 50.0, mb.origin.y + 50.0);
        CGSize sz = CGSizeMake(targetW, targetH);
        AXValueRef posVal = AXValueCreate(kAXValueTypeCGPoint, &pt);
        AXValueRef sizeVal = AXValueCreate(kAXValueTypeCGSize, &sz);
        AXUIElementSetAttributeValue(win, kAXSizeAttribute, sizeVal);
        AXUIElementSetAttributeValue(win, kAXPositionAttribute, posVal);
        AXUIElementSetAttributeValue(win, kAXSizeAttribute, sizeVal);
        CFRelease(posVal);
        CFRelease(sizeVal);
        CFRelease(win);
        CFRelease(appElem);
        gLastHash = 0;
        return YES;
    }
    CFRelease(appElem);
    return NO;
}

static int move_all_to_mac(void) {
    CGRect kb = safe_kindle_screen_bounds();
    CGRect mb = CGDisplayBounds(CGMainDisplayID());
    if (CGRectIsNull(mb) || CGRectIsEmpty(mb) || CGRectIsInfinite(mb)) {
        mb = CGRectMake(0, 0, 1440, 900);
    }
    NSArray<NSRunningApplication *> *apps = [[NSWorkspace sharedWorkspace] runningApplications];
    int count = 0;
    CGFloat offsetX = 60.0, offsetY = 50.0;
    for (NSRunningApplication *app in apps) {
        if (app.activationPolicy != NSApplicationActivationPolicyRegular) continue;
        AXUIElementRef appElem = create_app_elem(app.processIdentifier);
        if (!appElem) continue;
        
        BOOL movedThisApp = NO;
        CFArrayRef winList = NULL;
        if (AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute, (CFTypeRef *)&winList) == kAXErrorSuccess && winList) {
            CFIndex winCount = CFArrayGetCount(winList);
            for (CFIndex i = 0; i < winCount; i++) {
                AXUIElementRef win = (AXUIElementRef)CFArrayGetValueAtIndex(winList, i);
                AXValueRef posVal = NULL;
                AXValueRef szVal = NULL;
                CGPoint pt = CGPointZero;
                CGSize curSz = CGSizeZero;
                if (AXUIElementCopyAttributeValue(win, kAXPositionAttribute, (CFTypeRef *)&posVal) == kAXErrorSuccess && posVal) {
                    AXValueGetValue(posVal, kAXValueTypeCGPoint, &pt);
                    CFRelease(posVal);
                }
                if (AXUIElementCopyAttributeValue(win, kAXSizeAttribute, (CFTypeRef *)&szVal) == kAXErrorSuccess && szVal) {
                    AXValueGetValue(szVal, kAXValueTypeCGSize, &curSz);
                    CFRelease(szVal);
                }
                if (is_window_on_kindle(pt, curSz, kb)) {
                    ensure_window_movable(win);
                    CGFloat maxW = mb.size.width - 120.0; if (maxW < 600.0) maxW = 600.0;
                    CGFloat maxH = mb.size.height - 120.0; if (maxH < 400.0) maxH = 400.0;
                    CGFloat targetW = (1200.0 < maxW) ? 1200.0 : maxW;
                    CGFloat targetH = (800.0 < maxH) ? 800.0 : maxH;
                    CGPoint targetPt = CGPointMake(mb.origin.x + offsetX, mb.origin.y + offsetY);
                    CGSize sz = CGSizeMake(targetW, targetH);
                    AXValueRef newPos = AXValueCreate(kAXValueTypeCGPoint, &targetPt);
                    AXValueRef newSz = AXValueCreate(kAXValueTypeCGSize, &sz);
                    AXUIElementSetAttributeValue(win, kAXSizeAttribute, newSz);
                    AXUIElementSetAttributeValue(win, kAXPositionAttribute, newPos);
                    AXUIElementSetAttributeValue(win, kAXSizeAttribute, newSz);
                    CFRelease(newPos);
                    CFRelease(newSz);
                    offsetX += 35.0; offsetY += 25.0;
                    if (offsetX > 250.0) { offsetX = 60.0; offsetY = 50.0; }
                    count++;
                    movedThisApp = YES;
                }
            }
            CFRelease(winList);
        }
        
        if (!movedThisApp) {
            AXUIElementRef bestWin = find_best_window(appElem);
            if (bestWin) {
                AXValueRef posVal = NULL;
                AXValueRef szVal = NULL;
                CGPoint pt = CGPointZero;
                CGSize curSz = CGSizeZero;
                if (AXUIElementCopyAttributeValue(bestWin, kAXPositionAttribute, (CFTypeRef *)&posVal) == kAXErrorSuccess && posVal) {
                    AXValueGetValue(posVal, kAXValueTypeCGPoint, &pt);
                    CFRelease(posVal);
                }
                if (AXUIElementCopyAttributeValue(bestWin, kAXSizeAttribute, (CFTypeRef *)&szVal) == kAXErrorSuccess && szVal) {
                    AXValueGetValue(szVal, kAXValueTypeCGSize, &curSz);
                    CFRelease(szVal);
                }
                if (is_window_on_kindle(pt, curSz, kb)) {
                    ensure_window_movable(bestWin);
                    CGFloat maxW = mb.size.width - 120.0; if (maxW < 600.0) maxW = 600.0;
                    CGFloat maxH = mb.size.height - 120.0; if (maxH < 400.0) maxH = 400.0;
                    CGFloat targetW = (1200.0 < maxW) ? 1200.0 : maxW;
                    CGFloat targetH = (800.0 < maxH) ? 800.0 : maxH;
                    CGPoint targetPt = CGPointMake(mb.origin.x + offsetX, mb.origin.y + offsetY);
                    CGSize sz = CGSizeMake(targetW, targetH);
                    AXValueRef newPos = AXValueCreate(kAXValueTypeCGPoint, &targetPt);
                    AXValueRef newSz = AXValueCreate(kAXValueTypeCGSize, &sz);
                    AXUIElementSetAttributeValue(bestWin, kAXSizeAttribute, newSz);
                    AXUIElementSetAttributeValue(bestWin, kAXPositionAttribute, newPos);
                    AXUIElementSetAttributeValue(bestWin, kAXSizeAttribute, newSz);
                    CFRelease(newPos);
                    CFRelease(newSz);
                    offsetX += 35.0; offsetY += 25.0;
                    if (offsetX > 250.0) { offsetX = 60.0; offsetY = 50.0; }
                    count++;
                }
                CFRelease(bestWin);
            }
        }
        CFRelease(appElem);
    }
    gLastHash = 0;
    return count;
}

static NSString *cycle_next_app_to_kindle(CGFloat winH) {
    NSArray<NSDictionary *> *list = list_gui_apps();
    if (list.count == 0) return @"";
    NSInteger curIdx = -1;
    for (NSInteger i = 0; i < list.count; i++) {
        if ([list[i][@"active"] boolValue]) { curIdx = i; break; }
    }
    if (curIdx < 0) {
        for (NSInteger i = 0; i < list.count; i++) {
            if ([list[i][@"on_kindle"] boolValue]) { curIdx = i; break; }
        }
    }
    NSInteger nextIdx = (curIdx + 1) % list.count;
    NSDictionary *nextApp = list[nextIdx];
    NSString *name = nextApp[@"name"];
    move_app_to_kindle(name, winH);
    return name;
}

static void *udp_touch_thread(void *arg) {
    (void)arg;
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return NULL;
    int reuse = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));
#ifdef SO_REUSEPORT
    setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reuse, sizeof(reuse));
#endif
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(8092);
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    int bound = 0;
    for (int retry = 0; retry < 10; retry++) {
        if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
            bound = 1;
            break;
        }
        usleep(50000);
    }
    if (!bound) {
        fprintf(stderr, "ERROR: bind UDP port 8092 failed: %s\n", strerror(errno));
        close(fd);
        return NULL;
    }
    char buf[512];
    while (1) {
        ssize_t n = recv(fd, buf, sizeof(buf) - 1, 0);
        if (n <= 0) continue;
        buf[n] = '\0';
        char *p = buf;
        while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
        size_t len = strlen(p);
        while (len > 0 && (p[len - 1] == '\r' || p[len - 1] == '\n' || p[len - 1] == ' ')) {
            p[len - 1] = '\0';
            len--;
        }
        if (len == 0) continue;
        if (strncmp(p, "KEY ", 4) == 0) {
            const char *name = p + 4;
            execute_key_action(name);
            continue;
        }
        if (strncmp(p, "APP ", 4) == 0) {
            NSString *appName = [NSString stringWithUTF8String:(p + 4)];
            if (appName) {
                dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                    move_app_to_kindle(appName, 0);
                });
            }
            continue;
        }
        if (strcmp(p, "APP_NEXT") == 0) {
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                cycle_next_app_to_kindle(0);
            });
            continue;
        }
        if (strcmp(p, "APP_TO_MAC") == 0) {
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                move_front_to_mac();
            });
            continue;
        }
        if (strcmp(p, "APP_TO_MAC_ALL") == 0 || strcmp(p, "EXIT") == 0) {
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                move_all_to_mac();
            });
            continue;
        }
        if (strncmp(p, "WIN_FIT", 7) == 0) {
            double h = 0;
            if (sscanf(p + 7, "%lf", &h) != 1) h = 0;
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                fit_front_window((CGFloat)h);
            });
            continue;
        }
        if (strncmp(p, "ROTATE ", 7) == 0) {
            int rot = 0;
            if (sscanf(p + 7, "%d", &rot) == 1) {
                gLastRot = rot;
            }
            continue;
        }
        if (strncmp(p, "TYPE ", 5) == 0) {
            NSData *d = [[NSData alloc] initWithBase64EncodedString:@(p + 5) options:NSDataBase64DecodingIgnoreUnknownCharacters];
            NSString *t = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
            if (t) type_text(t);
            continue;
        }
        const char *cmd = (strncmp(p, "TOUCH ", 6) == 0) ? p + 6 : p;
        @autoreleasepool {
            handle_touch(cmd, NO);
        }
    }
    close(fd);
    return NULL;
}



// Ensure that the application on Kindle is frontmost and active before typing
static void ensure_kindle_app_active(void) {
    CGRect kb = safe_kindle_screen_bounds();
    NSRunningApplication *frontApp = [[NSWorkspace sharedWorkspace] frontmostApplication];
    if (frontApp && frontApp.processIdentifier == gLastActiveKindlePid) {
        return; // Already the active Kindle app
    }
    if (frontApp) {
        AXUIElementRef appElem = create_app_elem(frontApp.processIdentifier);
        if (appElem) {
            CFArrayRef appWins = NULL;
            AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute, (CFTypeRef *)&appWins);
            if (appWins) {
                for (CFIndex i = 0; i < CFArrayGetCount(appWins); i++) {
                    AXUIElementRef win = (AXUIElementRef)CFArrayGetValueAtIndex(appWins, i);
                    AXValueRef posVal = NULL;
                    CGPoint pt = CGPointZero;
                    if (AXUIElementCopyAttributeValue(win, kAXPositionAttribute, (CFTypeRef *)&posVal) == kAXErrorSuccess && posVal) {
                        AXValueGetValue(posVal, kAXValueTypeCGPoint, &pt);
                        CFRelease(posVal);
                        if (pt.x >= kb.origin.x - 20.0 && pt.x < CGRectGetMaxX(kb)) {
                            CFRelease(appWins);
                            CFRelease(appElem);
                            gLastActiveKindlePid = frontApp.processIdentifier;
                            return; // Front app already has active window on Kindle
                        }
                    }
                }
                CFRelease(appWins);
            }
            CFRelease(appElem);
        }
    }

    // Front app is not on Kindle: find the window on Kindle and activate it cleanly
    CFArrayRef winList = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    if (winList) {
        for (NSDictionary *w in (__bridge NSArray *)winList) {
            int layer = [w[(__bridge NSString *)kCGWindowLayer] intValue];
            if (layer != 0) continue;
            NSDictionary *b = w[(__bridge NSString *)kCGWindowBounds];
            CGFloat x = [b[@"X"] doubleValue];
            CGFloat y = [b[@"Y"] doubleValue];
            CGFloat width = [b[@"Width"] doubleValue];
            CGFloat height = [b[@"Height"] doubleValue];
            CGRect r = CGRectMake(x, y, width, height);
            CGRect inter = CGRectIntersection(r, kb);
            if (!CGRectIsNull(inter) && (inter.size.width * inter.size.height > 10000.0)) {
                int pid = [w[(__bridge NSString *)kCGWindowOwnerPID] intValue];
                NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
                if (app && app.activationPolicy == NSApplicationActivationPolicyRegular) {
                    gLastActiveKindlePid = pid;
                    AXUIElementRef aElem = create_app_elem(pid);
                    if (aElem) {
                        AXUIElementSetAttributeValue(aElem, (CFStringRef)kAXFrontmostAttribute, kCFBooleanTrue);
                        CFArrayRef aWins = NULL;
                        AXUIElementCopyAttributeValue(aElem, kAXWindowsAttribute, (CFTypeRef *)&aWins);
                        if (aWins) {
                            for (CFIndex i = 0; i < CFArrayGetCount(aWins); i++) {
                                AXUIElementRef tw = (AXUIElementRef)CFArrayGetValueAtIndex(aWins, i);
                                AXUIElementPerformAction(tw, kAXRaiseAction);
                                AXUIElementSetAttributeValue(tw, kAXMainAttribute, kCFBooleanTrue);
                            }
                            CFRelease(aWins);
                        }
                        CFRelease(aElem);
                    }
                    [app activateWithOptions:NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps];
                    break;
                }
            }
        }
        CFRelease(winList);
    }
}

// ---- Друк: TYPE <base64 utf8> вводить текст як unicode-натискання; KEY <name> натискає службову клавішу.
static void post_key(CGKeyCode code) {
    CGEventRef ev = CGEventCreate(NULL);
    CGPoint cur = CGEventGetLocation(ev);
    CFRelease(ev);
    if (gDid != 0) {
        CGRect b = CGDisplayBounds(gDid);
        if (CGRectContainsPoint(b, cur)) {
            ensure_kindle_app_active();
        }
    }
    CGEventRef d = CGEventCreateKeyboardEvent(NULL, code, true);  CGEventPost(kCGHIDEventTap, d); CFRelease(d);
    usleep(5000);
    CGEventRef u = CGEventCreateKeyboardEvent(NULL, code, false); CGEventPost(kCGHIDEventTap, u); CFRelease(u);
}

static void post_key_combo(CGKeyCode code, CGEventFlags flags) {
    CGEventRef ev = CGEventCreate(NULL);
    CGPoint cur = CGEventGetLocation(ev);
    CFRelease(ev);
    if (gDid != 0) {
        CGRect b = CGDisplayBounds(gDid);
        if (CGRectContainsPoint(b, cur)) {
            ensure_kindle_app_active();
        }
    }
    CGEventRef d = CGEventCreateKeyboardEvent(NULL, code, true);
    CGEventSetFlags(d, flags);
    CGEventPost(kCGHIDEventTap, d);
    CFRelease(d);
    usleep(5000);
    CGEventRef u = CGEventCreateKeyboardEvent(NULL, code, false);
    CGEventSetFlags(u, flags);
    CGEventPost(kCGHIDEventTap, u);
    CFRelease(u);
}

static void type_text(NSString *text) {
    ensure_kindle_app_active();
    for (NSUInteger i = 0; i < text.length; ) {
        NSRange r = [text rangeOfComposedCharacterSequenceAtIndex:i];
        unichar ch = [text characterAtIndex:i];
        if (ch == '\n') { post_key(36); usleep(20000); i = NSMaxRange(r); continue; }
        unichar buf[8]; NSUInteger len = r.length > 8 ? 8 : r.length; [text getCharacters:buf range:NSMakeRange(r.location, len)];
        CGEventRef d = CGEventCreateKeyboardEvent(NULL, 0, true);  CGEventKeyboardSetUnicodeString(d, len, buf); CGEventPost(kCGHIDEventTap, d); CFRelease(d);
        CGEventRef u = CGEventCreateKeyboardEvent(NULL, 0, false); CGEventKeyboardSetUnicodeString(u, len, buf); CGEventPost(kCGHIDEventTap, u); CFRelease(u);
        usleep(12000);
        i = NSMaxRange(r);
    }
}

static int key_code(const char *name) {
    if (!strcmp(name, "return") || !strcmp(name, "enter")) return 36;
    if (!strcmp(name, "backspace") || !strcmp(name, "delete")) return 51;
    if (!strcmp(name, "tab")) return 48;
    if (!strcmp(name, "escape") || !strcmp(name, "esc")) return 53;
    if (!strcmp(name, "space")) return 49;
    if (!strcmp(name, "left")) return 123;
    if (!strcmp(name, "right")) return 124;
    if (!strcmp(name, "down")) return 125;
    if (!strcmp(name, "up")) return 126;
    return -1;
}

static BOOL execute_key_action(const char *name) {
    if (!name || !*name) return NO;
    if (!strcmp(name, "windows") || !strcmp(name, "mission_control") || !strcmp(name, "all_windows") || !strcmp(name, "expose")) {
        trigger_mission_control(); return YES;
    }
    if (!strcmp(name, "show_desktop") || !strcmp(name, "desktop")) {
        post_key_combo(103, 0); // F11 Show Desktop
        return YES;
    }
    if (!strcmp(name, "launchpad")) {
        NSURL *url = [NSURL fileURLWithPath:@"/System/Applications/Launchpad.app"];
        [[NSWorkspace sharedWorkspace] openURL:url];
        return YES;
    }
    if (!strcmp(name, "app_next")) { cycle_next_app_to_kindle(0); return YES; }
    if (!strcmp(name, "app_to_mac")) { move_front_to_mac(); return YES; }
    if (!strcmp(name, "app_to_mac_all") || !strcmp(name, "exit")) { move_all_to_mac(); return YES; }
    if (!strcmp(name, "cmd_tab") || !strcmp(name, "app_switch")) {
        post_key_combo(48, kCGEventFlagMaskCommand); return YES;
    }
    if (!strcmp(name, "app_fullscreen") || !strcmp(name, "cmd_ctrl_f")) {
        post_key_combo(3, kCGEventFlagMaskCommand | kCGEventFlagMaskControl); return YES;
    }
    if (!strcmp(name, "cmd_c")) { post_key_combo(8, kCGEventFlagMaskCommand); return YES; }
    if (!strcmp(name, "cmd_v")) { post_key_combo(9, kCGEventFlagMaskCommand); return YES; }
    if (!strcmp(name, "cmd_z")) { post_key_combo(6, kCGEventFlagMaskCommand); return YES; }
    if (!strcmp(name, "cmd_a")) { post_key_combo(0, kCGEventFlagMaskCommand); return YES; }
    if (!strcmp(name, "cmd_s")) { post_key_combo(1, kCGEventFlagMaskCommand); return YES; }
    if (!strcmp(name, "cmd_w")) { post_key_combo(13, kCGEventFlagMaskCommand); return YES; }
    if (!strcmp(name, "cmd_q")) { post_key_combo(12, kCGEventFlagMaskCommand); return YES; }
    if (!strcmp(name, "spotlight") || !strcmp(name, "cmd_space")) { post_key_combo(49, kCGEventFlagMaskCommand); return YES; }
    if (!strcmp(name, "ctrl_left")) { post_key_combo(123, kCGEventFlagMaskControl); return YES; }
    if (!strcmp(name, "ctrl_right")) { post_key_combo(124, kCGEventFlagMaskControl); return YES; }
    if (!strcmp(name, "ctrl_down")) { post_key_combo(125, kCGEventFlagMaskControl); return YES; }
    if (!strcmp(name, "ctrl_up")) { post_key_combo(126, kCGEventFlagMaskControl); return YES; }
    if (!strcmp(name, "cmd_plus") || !strcmp(name, "zoom_in")) { post_key_combo(24, kCGEventFlagMaskCommand); return YES; }
    if (!strcmp(name, "cmd_minus") || !strcmp(name, "zoom_out")) { post_key_combo(27, kCGEventFlagMaskCommand); return YES; }
    if (!strcmp(name, "cmd_zero") || !strcmp(name, "zoom_reset")) { post_key_combo(29, kCGEventFlagMaskCommand); return YES; }
    if (!strcmp(name, "sidebar") || !strcmp(name, "toggle_sidebar") || !strcmp(name, "cmd_opt_s")) {
        post_key_combo(1, kCGEventFlagMaskCommand | kCGEventFlagMaskAlternate); return YES; // Cmd-Opt-S
    }
    int c = key_code(name);
    if (c >= 0) { post_key((CGKeyCode)c); return YES; }
    return NO;
}

static void handle_command(NSString *line) {
    if (!line || line.length == 0) return;
    const char *s = line.UTF8String;
    unsigned int w = 0, h = 0;
    if (strcmp(s, "QUIT") == 0) { move_all_to_mac(); exit(0); }
    if (strcmp(s, "INFO") == 0) { print_info(); return; }
    int show = 0;
    if (sscanf(s, "CURSOR_SHOW %d", &show) == 1) { gShowCursor = show ? YES : NO; gFilter = nil; gLastHash = 0; printf("CURSOR_SHOW %d\n", show); fflush(stdout); return; }
    if (strncmp(s, "TOUCH ", 6) == 0) { handle_touch(s + 6, YES); return; }
    if (strncmp(s, "TYPE ", 5) == 0) {
        NSData *d = [[NSData alloc] initWithBase64EncodedString:@(s + 5) options:NSDataBase64DecodingIgnoreUnknownCharacters];
        NSString *t = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
        if (!t) { printf("ERROR type base64\n"); fflush(stdout); return; }
        type_text(t);
        printf("TYPED %lu\n", (unsigned long)t.length); fflush(stdout); return;
    }
    if (strncmp(s, "KEY ", 4) == 0) {
        const char *name = s + 4;
        if (execute_key_action(name)) {
            printf("KEYED %s\n", name); fflush(stdout);
        } else {
            printf("ERROR key name\n"); fflush(stdout);
        }
        return;
    }
    if (strcmp(s, "APPS") == 0) {
        NSArray *apps = list_gui_apps();
        NSData *d = [NSJSONSerialization dataWithJSONObject:apps options:0 error:nil];
        NSString *j = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : @"[]";
        printf("APPS %s\n", j.UTF8String); fflush(stdout); return;
    }
    if (strncmp(s, "APP_TO_KINDLE ", 14) == 0) {
        NSString *raw = [[NSString stringWithUTF8String:(s + 14)] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        double h = 0;
        NSString *appName = raw;
        NSRange lastSpace = [raw rangeOfString:@" " options:NSBackwardsSearch];
        if (lastSpace.location != NSNotFound) {
            NSString *maybeNum = [raw substringFromIndex:lastSpace.location + 1];
            double maybeH = 0;
            if (sscanf(maybeNum.UTF8String, "%lf", &maybeH) == 1 && maybeH > 100) {
                h = maybeH;
                appName = [raw substringToIndex:lastSpace.location];
            }
        }
        move_app_to_kindle(appName, (CGFloat)h);
        printf("APP_MOVED %s %d\n", appName.UTF8String ?: "", gActualWinBottomPx); fflush(stdout); return;
    }
    if (strcmp(s, "APP_TO_MAC") == 0) {
        move_front_to_mac();
        printf("APP_MOVED_MAC\n"); fflush(stdout); return;
    }
    if (strcmp(s, "APP_TO_MAC_ALL") == 0 || strcmp(s, "EXIT") == 0) {
        int count = move_all_to_mac();
        printf("APP_MOVED_ALL %d\n", count); fflush(stdout); return;
    }
    if (strncmp(s, "APP_NEXT", 8) == 0) {
        double h = 0;
        sscanf(s + 8, "%lf", &h);
        NSString *n = cycle_next_app_to_kindle((CGFloat)h);
        printf("APP_NEXT %s %d\n", n.UTF8String ?: "", gActualWinBottomPx); fflush(stdout); return;
    }
    if (strncmp(s, "WIN_FIT ", 8) == 0) {
        double h = 0;
        if (sscanf(s + 8, "%lf", &h) == 1) {
            fit_front_window((CGFloat)h);
            printf("WIN_FITTED %.0f %d\n", h, gActualWinBottomPx); fflush(stdout); return;
        }
    }
    double gx = 0, gy = 0;
    if (sscanf(s, "WARP %lf %lf", &gx, &gy) == 2) {      // повернути курсор у глобальну точку (тести)
        CGPoint p = CGPointMake(gx, gy);
        CGWarpMouseCursorPosition(p); post_mouse(kCGEventMouseMoved, p, kCGMouseButtonLeft, 0);
        printf("WARPED %.1f %.1f\n", gx, gy); fflush(stdout); return;
    }
    if (strcmp(s, "CURSOR") == 0) {
        CGEventRef e = CGEventCreate(NULL); CGPoint c = CGEventGetLocation(e); CFRelease(e);
        printf("CURSOR %.1f %.1f\n", c.x, c.y); fflush(stdout); return;
    }
    if (sscanf(s, "RESIZE %u %u", &w, &h) == 2 && w > 0 && h > 0) {
        // Перестворення дисплея в тому ж процесі не дає списку режимів (CGDisplayCopyAllDisplayModes = NULL,
        // виміряно на macOS 26.5.2). Ресайз робить супервізор перезапуском процесу.
        printf("RESIZED %u %u 0 restart-required\n", w, h); fflush(stdout);
        return;
    }
    char path[1024]; int rot = 0, contrast = 100, force = 0, cropW = 0, cropH = 0, invert = 0, outW = 0, outH = 0;
    int k = sscanf(s, "CAP %1023s %d %d %d %d %d %d %d %d", path, &rot, &contrast, &force, &cropW, &cropH, &invert, &outW, &outH);
    if (k >= 1) { do_capture(gDid, @(path), rot, contrast, force, cropW, cropH, invert, outW, outH); return; }
    printf("ERROR unknown command\n"); fflush(stdout);
}

static void sig_exit_handler(int sig) {
    (void)sig;
    move_all_to_mac();
    exit(0);
}

static void *stdin_thread(void *arg) {
    (void)arg;
    char line[1200];
    while (fgets(line, sizeof(line), stdin) != NULL) {
        @autoreleasepool {
            NSString *s = [[NSString stringWithUTF8String:line]
                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            handle_command(s);
        }
    }
    move_all_to_mac();
    exit(0);  // EOF на stdin — супервізор пішов, дисплей прибираємо
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        signal(SIGTERM, sig_exit_handler);
        signal(SIGINT, sig_exit_handler);
        setvbuf(stdout, NULL, _IOLBF, 0);
        fprintf(stderr, "accessibility trusted: %d\n", (int)AXIsProcessTrusted());
        if (!CGPreflightScreenCaptureAccess()) {
            fprintf(stderr, "WARN: немає дозволу Screen Recording — запитую (System Settings > Privacy > Screen Recording)\n");
            CGRequestScreenCaptureAccess();
        }
        if (argc > 1 && strcmp(argv[1], "cap") == 0) {
            gDid = (argc > 2) ? (CGDirectDisplayID)strtoul(argv[2], NULL, 10) : 0;
            if (gDid == 0) gDid = CGMainDisplayID();
            printf("CAP_READY %u\n", gDid); fflush(stdout);
            pthread_t t; pthread_create(&t, NULL, stdin_thread, NULL); pthread_detach(t);
            pthread_t ut; pthread_create(&ut, NULL, udp_touch_thread, NULL); pthread_detach(ut);
            dispatch_main();
        }
        unsigned int pxW = (argc > 1) ? (unsigned int)atoi(argv[1]) : 1236;
        unsigned int pxH = (argc > 2) ? (unsigned int)atoi(argv[2]) : 1648;
        gHiDPI          = (argc > 3) ? (unsigned int)atoi(argv[3]) : 1;
        double ppi      = (argc > 4) ? atof(argv[4]) : 300.0;
        NSString *name  = (argc > 5) ? @(argv[5]) : @"Kindle";

        gPreMain = CGMainDisplayID(); gPpi = ppi; gName = name;
        Class descCls = NSClassFromString(@"CGVirtualDisplayDescriptor");
        gSetCls  = NSClassFromString(@"CGVirtualDisplaySettings");
        gModeCls = NSClassFromString(@"CGVirtualDisplayMode");
        Class dispCls = NSClassFromString(@"CGVirtualDisplay");
        if (!descCls || !gSetCls || !gModeCls || !dispCls) {
            fprintf(stderr, "ERROR: CGVirtualDisplay API недоступний\n"); return 2;
        }
        if (!create_display(pxW, pxH)) { fprintf(stderr, "ERROR: не вдалося створити дисплей %ux%u\n", pxW, pxH); return 3; }
        printf("DISPLAY_ID %u\n", gDid); fflush(stdout);
        print_info();
        pthread_t t; pthread_create(&t, NULL, stdin_thread, NULL); pthread_detach(t);
        pthread_t ut; pthread_create(&ut, NULL, udp_touch_thread, NULL); pthread_detach(ut);
        dispatch_main();
    }
    return 0;
}
