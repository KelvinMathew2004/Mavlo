#ifndef GL_SILENCE_DEPRECATION
#define GL_SILENCE_DEPRECATION 1
#endif
#import "MovieView.h"
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>
#import <OpenGL/CGLIOSurface.h>
#import <OpenGL/OpenGL.h>
#import <OpenGL/gl3.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#import <math.h>
#import <mpv/client.h>
#import <mpv/render_gl.h>
#import <os/lock.h>
#import <stdatomic.h>

// FourCC for 64-bit IEEE half-float RGBA (kCVPixelFormatType_64RGBAHalf = 'RGhA').
static const uint32_t kDefusePixelFormat64RGBAHalf = 0x52476841;

static void *lookupGLProc(void *ctx, const char *name) {
    (void)ctx;
    return dlsym(RTLD_DEFAULT, name);
}

// Runtime protocols for Apple Silicon MetalFX (loaded dynamically via dlopen so no extra linker flags are needed).
@protocol DefuseMTLFXSpatialScalerDescriptor <NSObject>
@property (nonatomic) NSUInteger inputWidth;
@property (nonatomic) NSUInteger inputHeight;
@property (nonatomic) NSUInteger outputWidth;
@property (nonatomic) NSUInteger outputHeight;
@property (nonatomic) MTLPixelFormat colorTextureFormat;
@property (nonatomic) MTLPixelFormat outputTextureFormat;
@property (nonatomic) NSInteger colorProcessingMode;
- (nullable id)newSpatialScalerWithDevice:(id<MTLDevice>)device;
@end

@protocol DefuseMTLFXSpatialScaler <NSObject>
@property (nonatomic, retain, nullable) id<MTLTexture> colorTexture;
@property (nonatomic, retain, nullable) id<MTLTexture> outputTexture;
@property (nonatomic) NSUInteger inputContentWidth;
@property (nonatomic) NSUInteger inputContentHeight;
- (void)encodeToCommandBuffer:(id<MTLCommandBuffer>)commandBuffer;
@end

@interface MovieView ()
- (void)scheduleRender;
- (void)updateLayerColorSpaceAndMetadata;
- (void)destroyIOSurfaceBridge;
- (BOOL)ensureIOSurfaceWidth:(int)w height:(int)h;
- (BOOL)ensureSnapshotTexture;
- (void)handleDisplayLinkTick:(CADisplayLink *)link API_AVAILABLE(macos(14.0));
- (void)stopDisplayLink;
@end

@interface MovieDisplayLinkProxy : NSObject
@property (nonatomic, weak) MovieView *target;
@end

@implementation MovieDisplayLinkProxy
- (void)tick:(CADisplayLink *)link API_AVAILABLE(macos(14.0)) {
    [self.target handleDisplayLinkTick:link];
}
@end

static void mpvRedrawCallback(void *ctx) {
    MovieView *view = (__bridge MovieView *)ctx;
    [view scheduleRender];
}

// Uniform payload shared by the Metal passthrough, extract, blur, snapshot, and composite shaders.
typedef struct {
    float rect[4];       // active movie rect in normalized [0..1] UV space (x, y, w, h)
    float step[2];       // separable Gaussian blur texel step
    float screenSize[2]; // output backing dimensions in pixels
    float brightness;    // ambient glow brightness multiplier
    float spread;        // ambient glow spread / falloff reach
    float isHDR;         // 1.0 when outputting PQ/HLG HDR EDR, 0.0 for SDR
    float dynamicGain;   // subtle HDR10+ / DV RPU dynamic scene exposure shaping (1.0 neutral)
    float temporalAlpha; // exponential smoothing factor for flicker-free ambient glow
    float shadowToeLift; // localized bright-room SDR/projector shadow-toe lift (0.0 neutral)
    float _pad[2];
} AmbientUniforms;

static NSString *const kMetalShadersSource =
@"#include <metal_stdlib>\n"
 "using namespace metal;\n"
 "\n"
 "struct VertexOut {\n"
 "    float4 position [[position]];\n"
 "    float2 uv;\n"
 "};\n"
 "\n"
 "struct AmbientUniforms {\n"
 "    float4 rect;\n"
 "    float2 step;\n"
 "    float2 screenSize;\n"
 "    float brightness;\n"
 "    float spread;\n"
 "    float isHDR;\n"
 "    float dynamicGain;\n"
 "    float temporalAlpha;\n"
 "    float shadowToeLift;\n"
 "    float _pad1;\n"
 "    float _pad2;\n"
 "};\n"
 "\n"
 "vertex VertexOut vertFullscreen(uint vid [[vertex_id]]) {\n"
 "    VertexOut out;\n"
 "    float2 pos = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? -3.0 : 1.0);\n"
 "    out.position = float4(pos, 0.0, 1.0);\n"
 "    out.uv = float2((pos.x + 1.0) * 0.5, (1.0 - pos.y) * 0.5);\n"
 "    return out;\n"
 "}\n"
 "\n"
 "static inline float3 applyDynamicSceneTrim(float3 rgb, float gain, float isHDR) {\n"
 "    if (isHDR > 0.5 || abs(gain - 1.0) < 0.002) return rgb;\n"
 "    // Subtle knee-protected scene gain driven by HDR10+ / DV RPU luminance metadata on SDR projectors.\n"
 "    float3 c = max(rgb, float3(0.0));\n"
 "    float3 scaled = c * gain;\n"
 "    float3 soft = scaled / (1.0 + max(scaled - 0.85, float3(0.0)) * 0.65);\n"
 "    return clamp(mix(scaled, soft, smoothstep(0.80, 1.05, c)), float3(0.0), float3(1.0));\n"
 "}\n"
 "\n"
 "static inline float3 applyShadowToeLift(float3 rgb, float lift, float isHDR) {\n"
 "    if (isHDR > 0.5 || lift <= 0.0005) return rgb;\n"
 "    float3 c = max(rgb, float3(0.0));\n"
 "    float luma = dot(c, float3(0.2126, 0.7152, 0.0722));\n"
 "    float toe = smoothstep(0.0, 0.015, luma) * (1.0 - smoothstep(0.02, 0.16, luma));\n"
 "    return clamp(c + float3(lift * toe), float3(0.0), float3(1.0));\n"
 "}\n"
 "\n"
 "fragment half4 fragPassthrough(VertexOut in [[stage_in]],\n"
 "                               texture2d<half> videoTex [[texture(0)]],\n"
 "                               sampler linearSamp [[sampler(0)]],\n"
 "                               constant AmbientUniforms &u [[buffer(0)]]) {\n"
 "    float3 rgb = float3(videoTex.sample(linearSamp, in.uv).rgb);\n"
 "    rgb = applyDynamicSceneTrim(rgb, u.dynamicGain, u.isHDR);\n"
 "    rgb = applyShadowToeLift(rgb, u.shadowToeLift, u.isHDR);\n"
 "    return half4(half3(rgb), half(1.0));\n"
 "}\n"
 "\n"
 "fragment half4 fragExtract(VertexOut in [[stage_in]],\n"
 "                           texture2d<half> videoTex [[texture(0)]],\n"
 "                           sampler linearSamp [[sampler(0)]],\n"
 "                           constant AmbientUniforms &u [[buffer(0)]]) {\n"
 "    float2 uv = u.rect.xy + clamp(in.uv, float2(0.012), float2(0.988)) * u.rect.zw;\n"
 "    float3 c = float3(videoTex.sample(linearSamp, uv).rgb);\n"
 "    return half4(half3(max(c, float3(0.0))), half(1.0));\n"
 "}\n"
 "\n"
 "fragment half4 fragSnapshot(VertexOut in [[stage_in]],\n"
 "                            texture2d<half> videoTex [[texture(0)]],\n"
 "                            sampler linearSamp [[sampler(0)]],\n"
 "                            constant AmbientUniforms &u [[buffer(0)]]) {\n"
 "    float2 uv = u.rect.xy + clamp(in.uv, float2(0.0), float2(1.0)) * u.rect.zw;\n"
 "    float3 c = clamp(float3(videoTex.sample(linearSamp, uv).rgb), float3(0.0), float3(1.0));\n"
 "    return half4(half3(c), half(1.0));\n"
 "}\n"
 "\n"
 "fragment half4 fragPiPCompose(VertexOut in [[stage_in]],\n"
 "                              texture2d<half> videoTex [[texture(0)]],\n"
 "                              texture2d<half> subTex [[texture(1)]],\n"
 "                              sampler linearSamp [[sampler(0)]],\n"
 "                              constant AmbientUniforms &u [[buffer(0)]]) {\n"
 "    float2 uv = u.rect.xy + clamp(in.uv, float2(0.0), float2(1.0)) * u.rect.zw;\n"
 "    float3 c = clamp(float3(videoTex.sample(linearSamp, uv).rgb), float3(0.0), float3(1.0));\n"
 "    half4 sub = subTex.sample(linearSamp, in.uv);\n"
 "    float a = clamp(float(sub.a), 0.0, 1.0);\n"
 "    float3 outRGB = c * (1.0 - a) + float3(sub.rgb);\n"
 "    return half4(half3(clamp(outRGB, float3(0.0), float3(1.0))), half(1.0));\n"
 "}\n"
 "\n"
 "fragment half4 fragTemporalBlend(VertexOut in [[stage_in]],\n"
 "                                 texture2d<half> prevTex [[texture(0)]],\n"
 "                                 texture2d<half> currTex [[texture(1)]],\n"
 "                                 sampler linearSamp [[sampler(0)]],\n"
 "                                 constant AmbientUniforms &u [[buffer(0)]]) {\n"
 "    float3 prev = float3(prevTex.sample(linearSamp, in.uv).rgb);\n"
 "    float3 curr = float3(currTex.sample(linearSamp, in.uv).rgb);\n"
 "    float3 blended = mix(prev, curr, clamp(u.temporalAlpha, 0.01, 1.0));\n"
 "    return half4(half3(max(blended, float3(0.0))), half(1.0));\n"
 "}\n"
 "\n"
 "fragment half4 fragBlur(VertexOut in [[stage_in]],\n"
 "                        texture2d<half> srcTex [[texture(0)]],\n"
 "                        sampler linearSamp [[sampler(0)]],\n"
 "                        constant AmbientUniforms &u [[buffer(0)]]) {\n"
 "    float3 sum = float3(srcTex.sample(linearSamp, in.uv).rgb) * 0.227027027;\n"
 "    sum += (float3(srcTex.sample(linearSamp, clamp(in.uv + u.step * 1.38461538, 0.002, 0.998)).rgb) +\n"
 "            float3(srcTex.sample(linearSamp, clamp(in.uv - u.step * 1.38461538, 0.002, 0.998)).rgb)) * 0.316216216;\n"
 "    sum += (float3(srcTex.sample(linearSamp, clamp(in.uv + u.step * 3.23076923, 0.002, 0.998)).rgb) +\n"
 "            float3(srcTex.sample(linearSamp, clamp(in.uv - u.step * 3.23076923, 0.002, 0.998)).rgb)) * 0.070270270;\n"
 "    return half4(half3(max(sum, float3(0.0))), half(1.0));\n"
 "}\n"
 "\n"
 "fragment half4 fragCompose(VertexOut in [[stage_in]],\n"
 "                           texture2d<half> videoTex [[texture(0)]],\n"
 "                           texture2d<half> blurNear [[texture(1)]],\n"
 "                           texture2d<half> blurFar  [[texture(2)]],\n"
 "                           sampler linearSamp [[sampler(0)]],\n"
 "                           constant AmbientUniforms &u [[buffer(0)]]) {\n"
 "    float2 rectMin = u.rect.xy;\n"
 "    float2 rectMax = u.rect.xy + u.rect.zw;\n"
 "    float2 rel = (in.uv - rectMin) / max(u.rect.zw, float2(0.0001));\n"
 "    if (rel.x >= 0.0 && rel.x <= 1.0 && rel.y >= 0.0 && rel.y <= 1.0) {\n"
 "        float2 px = 2.0 / max(u.screenSize, float2(1.0));\n"
 "        float2 safeUV = clamp(in.uv, rectMin + px, rectMax - px);\n"
 "        float3 rgb = float3(videoTex.sample(linearSamp, safeUV).rgb);\n"
 "        rgb = applyDynamicSceneTrim(rgb, u.dynamicGain, u.isHDR);\n"
 "        rgb = applyShadowToeLift(rgb, u.shadowToeLift, u.isHDR);\n"
 "        return half4(half3(rgb), half(1.0));\n"
 "    }\n"
 "    float leftPad = rectMin.x;\n"
 "    float rightPad = max(0.0, 1.0 - rectMax.x);\n"
 "    float topPad = rectMin.y;\n"
 "    float bottomPad = max(0.0, 1.0 - rectMax.y);\n"
 "    float dx = 0.0;\n"
 "    if (in.uv.x < rectMin.x && leftPad > 0.0005) dx = (rectMin.x - in.uv.x) / leftPad;\n"
 "    else if (in.uv.x > rectMax.x && rightPad > 0.0005) dx = (in.uv.x - rectMax.x) / rightPad;\n"
 "    float dy = 0.0;\n"
 "    if (in.uv.y < rectMin.y && topPad > 0.0005) dy = (rectMin.y - in.uv.y) / topPad;\n"
 "    else if (in.uv.y > rectMax.y && bottomPad > 0.0005) dy = (in.uv.y - rectMax.y) / bottomPad;\n"
 "    float dist = max(dx, dy);\n"
 "    float2 m = rel;\n"
 "    if (m.x < 0.0) m.x = -m.x * 0.55;\n"
 "    else if (m.x > 1.0) m.x = 1.0 - (m.x - 1.0) * 0.55;\n"
 "    if (m.y < 0.0) m.y = -m.y * 0.55;\n"
 "    else if (m.y > 1.0) m.y = 1.0 - (m.y - 1.0) * 0.55;\n"
 "    m = clamp(m, float2(0.015), float2(0.985));\n"
 "    float3 nearCol = float3(blurNear.sample(linearSamp, m).rgb);\n"
 "    float3 farCol  = float3(blurFar.sample(linearSamp,  m).rgb);\n"
 "    float blend = clamp(dist * 1.15 + 0.25 * u.spread, 0.0, 1.0);\n"
 "    float3 glow = mix(nearCol, farCol, blend);\n"
 "    float luma = dot(glow, float3(0.2126, 0.7152, 0.0722));\n"
 "    glow = mix(float3(luma), glow, 1.16);\n"
 "    float reach = max(0.22, u.spread * 0.92);\n"
 "    float fade = exp(-pow(max(dist / reach, 0.0001), 1.55) * 1.50);\n"
 "    float hdrScale = (u.isHDR > 0.5) ? 0.65 : 1.0;\n"
 "    float3 col = max(glow, float3(0.0)) * u.brightness * hdrScale * fade;\n"
 "    float noise = fract(sin(dot(in.uv * u.screenSize, float2(12.9898, 78.233))) * 43758.5453) - 0.5;\n"
 "    col = max(col + noise / 512.0, float3(0.0));\n"
 "    if (u.isHDR < 0.5) col = min(col, float3(1.0));\n"
 "    return half4(half3(col), half(1.0));\n"
 "}\n";

@implementation MovieView {
    mpv_handle *player;
    mpv_render_context *renderer;
    BOOL gpuNextActive;
    CAMetalLayer *vkLayer;

    CGLContextObj cglContext;
    GLuint ioFBO;
    GLuint ioGLTex;
    IOSurfaceRef ioSurface;
    int surfaceWidth;
    int surfaceHeight;

    id<MTLDevice> metalDevice;
    id<MTLCommandQueue> commandQueue;
    id<MTLRenderPipelineState> pipePassthrough;
    id<MTLRenderPipelineState> pipeExtract;
    id<MTLRenderPipelineState> pipeBlur;
    id<MTLRenderPipelineState> pipeCompose;
    id<MTLRenderPipelineState> pipeSnapshot;
    id<MTLRenderPipelineState> pipeTemporalBlend;
    id<MTLRenderPipelineState> pipePiPCompose;
    id<MTLTexture> emptySubTex;
    id<MTLTexture> pipSubTex;
    CVMetalTextureCacheRef pipTexCache;
    CVPixelBufferPoolRef pipPool;
    int displayLinkTickCount;
    int pipW;
    int pipH;
    os_unfair_lock pipLock;
    void (^pipFrameHandler)(CVPixelBufferRef pixelBuffer);
    NSString *pipSubText;
    BOOL pipSubItalic;
    BOOL pipSubBackdrop;
    NSString *pipSubFontDesign;
    BOOL pipSubDirty;
    BOOL pipSubHasContent;
    id<MTLSamplerState> linearSampler;
    id<MTLTexture> ioMetalTex;
    id<MTLTexture> blurA1;
    id<MTLTexture> blurA2;
    id<MTLTexture> blurB1;
    id<MTLTexture> blurB2;
    id<MTLTexture> ambientHistA;
    id<MTLTexture> ambientHistB;
    BOOL ambientHistoryValid;
    double lastAmbientUpdateTime;
    id<MTLTexture> snapshotTex;
    id<MTLTexture> lumaSampleTex;
    atomic_bool lumaSampleInFlight;
    atomic_bool frameAnalysisEnabled;
    atomic_bool liveResizing;
    double lastLumaSampleTime;
    os_unfair_lock lumaLock;
    double smoothedFrameLuma;
    double smoothedFrameChroma;
    double preferredVideoFPS;

    BOOL metalFXAvailable;
    BOOL metalFXEnabled;
    int videoSourceWidth;
    int videoSourceHeight;
    id<DefuseMTLFXSpatialScaler> spatialScaler;
    id<MTLTexture> metalFXOutTex;
    int metalFXInW;
    int metalFXInH;
    int metalFXOutW;
    int metalFXOutH;
    BOOL metalFXIsHDR;

    BOOL ambientEnabled;
    float ambientBrightness;
    float ambientSpread;
    float dynamicSceneGain;
    float shadowToeLift;

    BOOL edrEnabled;
    BOOL colorSpacePQ;
    BOOL wideGamut;
    double hdrMinLuma;
    double hdrMaxLuma;
    BOOL hdrIsHLG;
    NSData *hdrDisplayInfo;
    NSData *hdrContentInfo;

    dispatch_queue_t renderQueue;
    atomic_bool renderPending;
    atomic_bool shuttingDown;
    atomic_bool hasActiveDisplayLink;
    atomic_bool frameRequested;
    CADisplayLink *displayLink;
    MovieDisplayLinkProxy *displayLinkProxy;
    os_unfair_lock fpsLock;
    double lastVSyncTimestamp;
    double lastVSyncWall;
    double smoothedDisplayFPS;
    atomic_bool speakerTrackingEnabled;
    atomic_bool snapshotInFlight;
    double lastSnapshotTime;
    os_unfair_lock snapshotLock;
    NSData *latestSnapshotData;
    int latestSnapshotWidth;
    int latestSnapshotHeight;
    int cachedDrawableWidth;
    int cachedDrawableHeight;
}

#pragma mark - Layer & View Lifecycle

- (CALayer *)makeBackingLayer {
    return [CAMetalLayer layer];
}

- (CAMetalLayer *)metalLayer {
    return (CAMetalLayer *)self.layer;
}

- (instancetype)init {
    self = [super initWithFrame:NSMakeRect(0, 0, 960, 540)];
    if (!self) return nil;

    self.wantsLayer = YES;
    ambientEnabled = YES;
    ambientBrightness = 0.75f;
    ambientSpread = 0.95f;
    dynamicSceneGain = 1.0f;
    shadowToeLift = 0.0f;
    hdrMinLuma = 0.005;
    hdrMaxLuma = 1000.0;

    renderQueue = dispatch_queue_create("com.mavlo.metal.render", DISPATCH_QUEUE_SERIAL);
    atomic_init(&renderPending, false);
    atomic_init(&shuttingDown, false);
    atomic_init(&hasActiveDisplayLink, false);
    atomic_init(&frameRequested, false);
    fpsLock = OS_UNFAIR_LOCK_INIT;
    lastVSyncTimestamp = 0.0;
    lastVSyncWall = 0.0;
    smoothedDisplayFPS = 0.0;
    atomic_init(&speakerTrackingEnabled, false);
    atomic_init(&snapshotInFlight, false);
    atomic_init(&lumaSampleInFlight, false);
    atomic_init(&frameAnalysisEnabled, true);
    atomic_init(&liveResizing, false);
    lastSnapshotTime = 0.0;
    lastLumaSampleTime = 0.0;
    snapshotLock = OS_UNFAIR_LOCK_INIT;
    lumaLock = OS_UNFAIR_LOCK_INIT;
    pipLock = OS_UNFAIR_LOCK_INIT;
    pipSubText = @"";
    pipSubFontDesign = @"sans";
    smoothedFrameLuma = -1.0;
    smoothedFrameChroma = -1.0;
    preferredVideoFPS = 0.0;
    cachedDrawableWidth = 0;
    cachedDrawableHeight = 0;

    metalDevice = MTLCreateSystemDefaultDevice();
    commandQueue = [metalDevice newCommandQueue];

    CAMetalLayer *layer = [self metalLayer];
    layer.device = metalDevice;
    layer.pixelFormat = MTLPixelFormatRGBA16Float;
    layer.maximumDrawableCount = 3;
    layer.displaySyncEnabled = YES;
    layer.framebufferOnly = YES;
    layer.opaque = YES;
    layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
    layer.contentsGravity = kCAGravityResizeAspect;
    CGFloat scale = NSScreen.mainScreen.backingScaleFactor;
    layer.contentsScale = (scale > 0.0) ? scale : 2.0;

    [self updateLayerColorSpaceAndMetadata];
    dispatch_async(renderQueue, ^{
        [self setupMetalPipelines];
    });
    return self;
}

- (BOOL)isOpaque {
    return YES;
}

- (void)stopDisplayLink {
    atomic_store(&hasActiveDisplayLink, false);
    CADisplayLink *old = displayLink;
    displayLink = nil;
    if (old) {
        if ([NSThread isMainThread]) { [old invalidate]; }
        else { dispatch_async(dispatch_get_main_queue(), ^{ [old invalidate]; }); }
    }
}

- (double)measuredDisplayFPS {
    os_unfair_lock_lock(&fpsLock);
    double fps = smoothedDisplayFPS;
    os_unfair_lock_unlock(&fpsLock);
    return fps;
}

- (void)applyProMotionFrameRateRange API_AVAILABLE(macos(14.0)) {
    if (!displayLink) return;
    double maxHz = (double)(self.window.screen.maximumFramesPerSecond ?: 60);
    if (maxHz < 90.0 || preferredVideoFPS < 20.0) {
        displayLink.preferredFrameRateRange = CAFrameRateRangeDefault;
        return;
    }
    double target = 120.0;
    if (fabs(preferredVideoFPS - 25.0) < 0.6 || fabs(preferredVideoFPS - 50.0) < 0.6) {
        target = (maxHz >= 100.0) ? 100.0 : 50.0;
    } else if (fabs(preferredVideoFPS - 23.976) < 0.25 || fabs(preferredVideoFPS - 24.0) < 0.25) {
        target = (maxHz >= 120.0) ? 120.0 : 48.0;
    } else if (fabs(preferredVideoFPS - 29.97) < 0.25 || fabs(preferredVideoFPS - 30.0) < 0.25 || fabs(preferredVideoFPS - 59.94) < 0.5 || fabs(preferredVideoFPS - 60.0) < 0.5) {
        target = (maxHz >= 120.0) ? 120.0 : 60.0;
    }
    float f = (float)fmin(maxHz, target);
    displayLink.preferredFrameRateRange = CAFrameRateRangeMake(f, f, f);
}

- (void)setPreferredVideoFPS:(double)fps {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->preferredVideoFPS = fps;
        if (@available(macOS 14.0, *)) {
            [self applyProMotionFrameRateRange];
        }
    });
}

- (void)setLiveResizing:(BOOL)resizing {
    atomic_store(&liveResizing, resizing);
    if (!resizing) {
        [self syncLayerMetrics];
        [self scheduleRender];
    }
}

- (void)setFrameAnalysisEnabled:(BOOL)enabled {
    atomic_store(&frameAnalysisEnabled, enabled);
}

- (double)currentFrameAverageChroma {
    os_unfair_lock_lock(&lumaLock);
    double v = smoothedFrameChroma;
    os_unfair_lock_unlock(&lumaLock);
    return v;
}

- (void)handleDisplayLinkTick:(CADisplayLink *)link API_AVAILABLE(macos(14.0)) {
    if (atomic_load(&shuttingDown)) return;
    displayLinkTickCount += 1;
    if (displayLinkTickCount < 24 && smoothedDisplayFPS > 1.0) {
        lastVSyncTimestamp = link.timestamp;
        return;
    }
    displayLinkTickCount = 0;
    double dt = link.targetTimestamp - link.timestamp;
    if ((dt <= 0.002 || dt >= 0.06) && lastVSyncTimestamp > 0.0) {
        dt = link.timestamp - lastVSyncTimestamp;
    }
    lastVSyncTimestamp = link.timestamp;
    if (dt > 0.002 && dt < 0.06) {
        double instFPS = 1.0 / dt;
        os_unfair_lock_lock(&fpsLock);
        smoothedDisplayFPS = (smoothedDisplayFPS > 1.0) ? (smoothedDisplayFPS * 0.85 + instFPS * 0.15) : instFPS;
        os_unfair_lock_unlock(&fpsLock);
    }
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    [self stopDisplayLink];
    if (self.window && !atomic_load(&shuttingDown)) {
        if (@available(macOS 14.0, *)) {
            if (!displayLinkProxy) {
                displayLinkProxy = [[MovieDisplayLinkProxy alloc] init];
                displayLinkProxy.target = self;
            }
            os_unfair_lock_lock(&fpsLock);
            lastVSyncTimestamp = 0.0;
            lastVSyncWall = CACurrentMediaTime();
            os_unfair_lock_unlock(&fpsLock);
            displayLink = [self displayLinkWithTarget:displayLinkProxy selector:@selector(tick:)];
            [self applyProMotionFrameRateRange];
            [displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
            atomic_store(&hasActiveDisplayLink, true);
        }
    }
    [self syncLayerMetrics];
    [self scheduleRender];
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    [self syncLayerMetrics];
    [self scheduleRender];
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    [self syncLayerMetrics];
    [self scheduleRender];
}

- (void)layout {
    [super layout];
    [self syncLayerMetrics];
    [self scheduleRender];
}

- (void)syncLayerMetrics {
    CGFloat scale = self.window.backingScaleFactor;
    if (scale <= 0.0) scale = NSScreen.mainScreen.backingScaleFactor;
    if (scale <= 0.0) scale = 2.0;
    CAMetalLayer *layer = [self metalLayer];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer.frame = self.bounds;
    layer.contentsScale = scale;
    if (vkLayer) {
        vkLayer.frame = self.bounds;
        vkLayer.contentsScale = scale;
    }
    CGSize px = CGSizeMake(round(self.bounds.size.width * scale), round(self.bounds.size.height * scale));
    if (px.width > 0 && px.height > 0) {
        layer.drawableSize = px;
        int w = (int)px.width;
        int h = (int)px.height;
        dispatch_async(renderQueue, ^{
            self->cachedDrawableWidth = w;
            self->cachedDrawableHeight = h;
        });
    }
    [CATransaction commit];
}

#pragma mark - Metal Pipeline & MetalFX Setup

- (id<MTLTexture>)makeBlurTextureWidth:(NSUInteger)w height:(NSUInteger)h {
    if (!metalDevice) return nil;
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                    width:w
                                                                                   height:h
                                                                                mipmapped:NO];
    desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModePrivate;
    return [metalDevice newTextureWithDescriptor:desc];
}

- (id<MTLRenderPipelineState>)makePipelineWithLibrary:(id<MTLLibrary>)lib
                                             fragment:(NSString *)fragName
                                          pixelFormat:(MTLPixelFormat)pixelFormat {
    MTLRenderPipelineDescriptor *desc = [[MTLRenderPipelineDescriptor alloc] init];
    desc.vertexFunction = [lib newFunctionWithName:@"vertFullscreen"];
    desc.fragmentFunction = [lib newFunctionWithName:fragName];
    desc.colorAttachments[0].pixelFormat = pixelFormat;
    NSError *err = nil;
    id<MTLRenderPipelineState> p = [metalDevice newRenderPipelineStateWithDescriptor:desc error:&err];
    if (err) NSLog(@"MovieView Metal pipeline (%@) error: %@", fragName, err);
    return p;
}

- (void)setupMetalPipelines {
    if (!metalDevice) return;
    NSError *err = nil;
    id<MTLLibrary> lib = [metalDevice newLibraryWithSource:kMetalShadersSource options:nil error:&err];
    if (!lib) {
        NSLog(@"MovieView Metal shader compile error: %@", err);
        return;
    }
    pipePassthrough = [self makePipelineWithLibrary:lib fragment:@"fragPassthrough" pixelFormat:MTLPixelFormatRGBA16Float];
    pipeExtract = [self makePipelineWithLibrary:lib fragment:@"fragExtract" pixelFormat:MTLPixelFormatRGBA16Float];
    pipeBlur = [self makePipelineWithLibrary:lib fragment:@"fragBlur" pixelFormat:MTLPixelFormatRGBA16Float];
    pipeCompose = [self makePipelineWithLibrary:lib fragment:@"fragCompose" pixelFormat:MTLPixelFormatRGBA16Float];
    pipeSnapshot = [self makePipelineWithLibrary:lib fragment:@"fragSnapshot" pixelFormat:MTLPixelFormatBGRA8Unorm];
    pipeTemporalBlend = [self makePipelineWithLibrary:lib fragment:@"fragTemporalBlend" pixelFormat:MTLPixelFormatRGBA16Float];
    pipePiPCompose = [self makePipelineWithLibrary:lib fragment:@"fragPiPCompose" pixelFormat:MTLPixelFormatBGRA8Unorm];

    MTLTextureDescriptor *ed = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:1 height:1 mipmapped:NO];
    ed.usage = MTLTextureUsageShaderRead;
    ed.storageMode = MTLStorageModeShared;
    emptySubTex = [metalDevice newTextureWithDescriptor:ed];
    uint32_t zeroPx = 0;
    [emptySubTex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&zeroPx bytesPerRow:4];

    MTLSamplerDescriptor *sd = [[MTLSamplerDescriptor alloc] init];
    sd.minFilter = MTLSamplerMinMagFilterLinear;
    sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    linearSampler = [metalDevice newSamplerStateWithDescriptor:sd];

    blurA1 = [self makeBlurTextureWidth:192 height:108];
    blurA2 = [self makeBlurTextureWidth:192 height:108];
    blurB1 = [self makeBlurTextureWidth:64 height:36];
    blurB2 = [self makeBlurTextureWidth:64 height:36];
    ambientHistA = [self makeBlurTextureWidth:192 height:108];
    ambientHistB = [self makeBlurTextureWidth:192 height:108];

    void *mfxHandle = dlopen("/System/Library/Frameworks/MetalFX.framework/MetalFX", RTLD_LAZY);
    if (mfxHandle && NSClassFromString(@"MTLFXSpatialScalerDescriptor") != Nil) {
        metalFXAvailable = YES;
    }
}

- (void)setMetalFXEnabled:(BOOL)enabled sourceWidth:(int)sourceWidth sourceHeight:(int)sourceHeight {
    dispatch_async(renderQueue, ^{
        self->metalFXEnabled = enabled;
        self->videoSourceWidth = sourceWidth;
        self->videoSourceHeight = sourceHeight;
        if (!enabled) {
            self->spatialScaler = nil;
            self->metalFXOutTex = nil;
            self->metalFXInW = 0;
            self->metalFXInH = 0;
            self->metalFXOutW = 0;
            self->metalFXOutH = 0;
        }
    });
    [self scheduleRender];
}

- (BOOL)ensureMetalFXInputW:(int)inW inputH:(int)inH outputW:(int)outW outputH:(int)outH isHDR:(BOOL)isHDR {
    if (!metalFXAvailable || !metalDevice) return NO;
    if (spatialScaler && metalFXOutTex &&
        metalFXInW == inW && metalFXInH == inH &&
        metalFXOutW == outW && metalFXOutH == outH &&
        metalFXIsHDR == isHDR) {
        return YES;
    }

    Class descCls = NSClassFromString(@"MTLFXSpatialScalerDescriptor");
    if (!descCls) return NO;

    id<DefuseMTLFXSpatialScalerDescriptor> desc = [[descCls alloc] init];
    desc.inputWidth = (NSUInteger)inW;
    desc.inputHeight = (NSUInteger)inH;
    desc.outputWidth = (NSUInteger)outW;
    desc.outputHeight = (NSUInteger)outH;
    desc.colorTextureFormat = MTLPixelFormatRGBA16Float;
    desc.outputTextureFormat = MTLPixelFormatRGBA16Float;
    // 2 = MTLFXSpatialScalerColorProcessingModeHDR, 0 = MTLFXSpatialScalerColorProcessingModePerceptual
    desc.colorProcessingMode = isHDR ? 2 : 0;

    id scalerObj = [desc newSpatialScalerWithDevice:metalDevice];
    if (!scalerObj) {
        spatialScaler = nil;
        metalFXOutTex = nil;
        return NO;
    }

    MTLTextureDescriptor *outDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                       width:(NSUInteger)outW
                                                                                      height:(NSUInteger)outH
                                                                                   mipmapped:NO];
    outDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    outDesc.storageMode = MTLStorageModePrivate;
    id<MTLTexture> outTex = [metalDevice newTextureWithDescriptor:outDesc];
    if (!outTex) {
        spatialScaler = nil;
        metalFXOutTex = nil;
        return NO;
    }

    spatialScaler = (id<DefuseMTLFXSpatialScaler>)scalerObj;
    metalFXOutTex = outTex;
    metalFXInW = inW;
    metalFXInH = inH;
    metalFXOutW = outW;
    metalFXOutH = outH;
    metalFXIsHDR = isHDR;
    return YES;
}

#pragma mark - Color Space, EDR Metadata & Ambient Configuration

- (void)updateLayerColorSpaceAndMetadata {
    CAMetalLayer *layer = [self metalLayer];
    layer.wantsExtendedDynamicRangeContent = edrEnabled;

    CFStringRef csName = kCGColorSpaceSRGB;
    if (edrEnabled && hdrIsHLG) {
        csName = kCGColorSpaceITUR_2100_HLG;
    } else if (edrEnabled && colorSpacePQ) {
        csName = kCGColorSpaceITUR_2100_PQ;
    } else if (wideGamut) {
        csName = kCGColorSpaceDisplayP3;
    }

    CGColorSpaceRef cs = CGColorSpaceCreateWithName(csName);
    if (cs) {
        layer.colorspace = cs;
        CGColorSpaceRelease(cs);
    }

    if (@available(macOS 10.15, *)) {
        if (edrEnabled && hdrIsHLG) {
            layer.EDRMetadata = [CAEDRMetadata HLGMetadata];
        } else if (edrEnabled && colorSpacePQ) {
            // For normalized ITUR_2100_PQ, 1.0 represents 10,000 nits.
            if (hdrDisplayInfo && hdrDisplayInfo.length == 24) {
                NSData *content = (hdrContentInfo && hdrContentInfo.length == 4) ? hdrContentInfo : nil;
                layer.EDRMetadata = [CAEDRMetadata HDR10MetadataWithDisplayInfo:hdrDisplayInfo
                                                                    contentInfo:content
                                                             opticalOutputScale:10000.0f];
            } else {
                float minL = (float)fmax(0.0, fmin(10.0, hdrMinLuma));
                float maxL = (float)fmax(100.0, fmin(10000.0, hdrMaxLuma));
                layer.EDRMetadata = [CAEDRMetadata HDR10MetadataWithMinLuminance:minL
                                                                    maxLuminance:maxL
                                                              opticalOutputScale:10000.0f];
            }
        } else {
            layer.EDRMetadata = nil;
        }
    }
}

- (void)setShadowToeLift:(double)lift {
    float clamped = (float)fmax(0.0, fmin(0.06, lift));
    dispatch_async(renderQueue, ^{
        self->shadowToeLift = clamped;
    });
    [self scheduleRender];
}

- (void)setAmbientEnabled:(BOOL)enabled brightness:(double)brightness spread:(double)spread {
    float b = (float)fmax(0.0, fmin(2.0, brightness));
    float s = (float)fmax(0.15, fmin(2.0, spread));
    dispatch_async(renderQueue, ^{
        self->ambientEnabled = enabled;
        self->ambientBrightness = b;
        self->ambientSpread = s;
        if (!enabled) self->ambientHistoryValid = NO;
    });
    [self scheduleRender];
}

- (void)setEDREnabled:(BOOL)enabled {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->edrEnabled == enabled) return;
        self->edrEnabled = enabled;
        [self updateLayerColorSpaceAndMetadata];
        [self scheduleRender];
    });
}

- (void)setColorSpacePQ:(BOOL)pq wideGamut:(BOOL)wide {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->colorSpacePQ == pq && self->wideGamut == wide) return;
        self->colorSpacePQ = pq;
        self->wideGamut = wide;
        [self updateLayerColorSpaceAndMetadata];
        [self scheduleRender];
    });
}

- (void)setHDRMetadataWithMinLuma:(double)minLuma maxLuma:(double)maxLuma isHLG:(BOOL)isHLG {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->hdrMinLuma = minLuma;
        self->hdrMaxLuma = maxLuma;
        self->hdrIsHLG = isHLG;
        [self updateLayerColorSpaceAndMetadata];
        [self scheduleRender];
    });
}

- (void)setHDRMasteringDisplayInfo:(nullable NSData *)displayInfo
                  contentLightInfo:(nullable NSData *)contentInfo
                           minLuma:(double)minLuma
                           maxLuma:(double)maxLuma
                             isHLG:(BOOL)isHLG {
    NSData *dispCopy = [displayInfo copy];
    NSData *contCopy = [contentInfo copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        self->hdrDisplayInfo = dispCopy;
        self->hdrContentInfo = contCopy;
        self->hdrMinLuma = minLuma;
        self->hdrMaxLuma = maxLuma;
        self->hdrIsHLG = isHLG;
        [self updateLayerColorSpaceAndMetadata];
        [self scheduleRender];
    });
}

- (void)setDynamicHDRMetadataWithMinLuma:(double)minLuma
                                 maxLuma:(double)maxLuma
                               scenePeak:(double)scenePeak
                             dynamicGain:(double)dynamicGain
                                   isHLG:(BOOL)isHLG {
    float clampedGain = (float)fmax(0.85, fmin(1.15, dynamicGain));
    double effectivePeak = (scenePeak >= 100.0 && scenePeak <= 10000.0) ? scenePeak : maxLuma;
    dispatch_async(renderQueue, ^{
        self->dynamicSceneGain = clampedGain;
    });
    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL changed = (fabs(self->hdrMinLuma - minLuma) > 0.0005 ||
                        fabs(self->hdrMaxLuma - effectivePeak) > 15.0 ||
                        self->hdrIsHLG != isHLG);
        if (changed) {
            self->hdrMinLuma = minLuma;
            self->hdrMaxLuma = effectivePeak;
            self->hdrIsHLG = isHLG;
            [self updateLayerColorSpaceAndMetadata];
        }
        [self scheduleRender];
    });
}


#pragma mark - Native Apple AVPictureInPictureController GPU Frame Feed

- (void)setPiPFrameHandler:(nullable void (^)(CVPixelBufferRef pixelBuffer))handler {
    os_unfair_lock_lock(&pipLock);
    pipFrameHandler = [handler copy];
    os_unfair_lock_unlock(&pipLock);
    if (handler) {
        [self scheduleRender];
    }
}

- (void)setPiPSubtitleText:(NSString *)text italic:(BOOL)italic backdrop:(BOOL)backdrop fontDesign:(NSString *)fontDesign {
    NSString *copyText = [text ?: @"" copy];
    NSString *copyDesign = [fontDesign ?: @"sans" copy];
    os_unfair_lock_lock(&pipLock);
    BOOL changed = ![pipSubText isEqualToString:copyText] || pipSubItalic != italic || pipSubBackdrop != backdrop || ![pipSubFontDesign isEqualToString:copyDesign];
    if (changed) {
        pipSubText = copyText;
        pipSubItalic = italic;
        pipSubBackdrop = backdrop;
        pipSubFontDesign = copyDesign;
        pipSubDirty = YES;
    }
    BOOL active = (pipFrameHandler != nil);
    os_unfair_lock_unlock(&pipLock);
    if (changed && active) {
        [self scheduleRender];
    }
}

- (void)destroyPiPBuffers {
    if (pipPool) {
        CVPixelBufferPoolRelease(pipPool);
        pipPool = NULL;
    }
    pipSubTex = nil;
    pipW = 0;
    pipH = 0;
    if (pipTexCache) {
        CVMetalTextureCacheFlush(pipTexCache, 0);
    }
}

- (BOOL)ensurePiPBuffersForAspect:(double)aspect {
    if (!metalDevice) return NO;
    double safeAR = fmax(0.5, fmin(3.5, aspect > 0.2 ? aspect : (16.0 / 9.0)));
    int targetW = 960;
    int targetH = ((int)llround((double)targetW / safeAR)) & ~1;
    if (targetH < 240) targetH = 240;
    if (targetH > 960) targetH = 960;

    if (!pipTexCache) {
        CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, metalDevice, NULL, &pipTexCache);
    }
    if (!pipTexCache) return NO;
    if (pipPool && pipW == targetW && pipH == targetH) return YES;

    [self destroyPiPBuffers];
    NSDictionary *poolAttrs = @{
        (id)kCVPixelBufferPoolMinimumBufferCountKey: @4
    };
    NSDictionary *pbAttrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferWidthKey: @(targetW),
        (id)kCVPixelBufferHeightKey: @(targetH),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        (id)kCVPixelBufferCGImageCompatibilityKey: @YES
    };
    CVReturn r = CVPixelBufferPoolCreate(kCFAllocatorDefault, (__bridge CFDictionaryRef)poolAttrs, (__bridge CFDictionaryRef)pbAttrs, &pipPool);
    if (r != kCVReturnSuccess || !pipPool) {
        [self destroyPiPBuffers];
        return NO;
    }
    pipW = targetW;
    pipH = targetH;
    os_unfair_lock_lock(&pipLock);
    pipSubDirty = YES;
    os_unfair_lock_unlock(&pipLock);
    return YES;
}

- (void)updatePiPSubtitleTextureIfNeeded {
    NSString *text = nil;
    BOOL italic = NO;
    BOOL backdrop = NO;
    NSString *design = nil;
    BOOL dirty = NO;
    os_unfair_lock_lock(&pipLock);
    dirty = pipSubDirty;
    if (dirty) {
        text = pipSubText;
        italic = pipSubItalic;
        backdrop = pipSubBackdrop;
        design = pipSubFontDesign;
        pipSubDirty = NO;
    }
    os_unfair_lock_unlock(&pipLock);
    if (!dirty || pipW <= 0 || pipH <= 0 || !metalDevice) return;

    NSString *trimmed = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) {
        pipSubHasContent = NO;
        return;
    }

    if (!pipSubTex || (int)pipSubTex.width != pipW || (int)pipSubTex.height != pipH) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:(NSUInteger)pipW height:(NSUInteger)pipH mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModeShared;
        pipSubTex = [metalDevice newTextureWithDescriptor:td];
    }
    if (!pipSubTex) return;

    size_t bpr = (size_t)pipW * 4;
    NSMutableData *buf = [NSMutableData dataWithLength:bpr * (size_t)pipH];
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGBitmapInfo info = kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst;
    CGContextRef cg = CGBitmapContextCreate(buf.mutableBytes, (size_t)pipW, (size_t)pipH, 8, bpr, cs, info);
    CGColorSpaceRelease(cs);
    if (!cg) return;

    CGContextClearRect(cg, CGRectMake(0, 0, pipW, pipH));
    // Flip CGContext so top-left is (0,0), matching Metal texture UV coordinates.
    CGContextTranslateCTM(cg, 0, pipH);
    CGContextScaleCTM(cg, 1.0, -1.0);

    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext *nsCtx = [NSGraphicsContext graphicsContextWithCGContext:cg flipped:YES];
    [NSGraphicsContext setCurrentContext:nsCtx];

    CGFloat fontSize = fmax(24.0, fmin(38.0, (CGFloat)pipH * 0.064));
    NSFont *baseFont = [NSFont systemFontOfSize:fontSize weight:NSFontWeightSemibold];
    if ([design isEqualToString:@"serif"]) {
        NSFontDescriptor *d = [[baseFont fontDescriptor] fontDescriptorWithDesign:NSFontDescriptorSystemDesignSerif];
        if (d) baseFont = [NSFont fontWithDescriptor:d size:fontSize] ?: baseFont;
    } else if ([design isEqualToString:@"rounded"]) {
        NSFontDescriptor *d = [[baseFont fontDescriptor] fontDescriptorWithDesign:NSFontDescriptorSystemDesignRounded];
        if (d) baseFont = [NSFont fontWithDescriptor:d size:fontSize] ?: baseFont;
    }
    if (italic) {
        baseFont = [[NSFontManager sharedFontManager] convertFont:baseFont toHaveTrait:NSItalicFontMask] ?: baseFont;
    }

    NSMutableParagraphStyle *para = [[NSMutableParagraphStyle alloc] init];
    para.alignment = NSTextAlignmentCenter;
    para.lineBreakMode = NSLineBreakByWordWrapping;

    NSShadow *shadow = [[NSShadow alloc] init];
    shadow.shadowColor = [[NSColor blackColor] colorWithAlphaComponent:0.95];
    shadow.shadowOffset = NSMakeSize(0, 2.0);
    shadow.shadowBlurRadius = 5.0;

    NSDictionary *attrs = @{
        NSFontAttributeName: baseFont,
        NSForegroundColorAttributeName: [NSColor whiteColor],
        NSParagraphStyleAttributeName: para,
        NSShadowAttributeName: shadow
    };
    NSAttributedString *attrStr = [[NSAttributedString alloc] initWithString:trimmed attributes:attrs];
    CGFloat maxTextW = (CGFloat)pipW * 0.86;
    NSRect bounds = [attrStr boundingRectWithSize:NSMakeSize(maxTextW, (CGFloat)pipH * 0.40)
                                          options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading];
    CGFloat textW = ceil(bounds.size.width);
    CGFloat textH = ceil(bounds.size.height);
    CGFloat bottomPad = fmax(22.0, (CGFloat)pipH * 0.055);
    NSRect drawRect = NSMakeRect(((CGFloat)pipW - textW) * 0.5, (CGFloat)pipH - textH - bottomPad, textW, textH);

    if (backdrop) {
        NSRect bgRect = NSInsetRect(drawRect, -18.0, -9.0);
        NSBezierPath *pill = [NSBezierPath bezierPathWithRoundedRect:bgRect xRadius:12.0 yRadius:12.0];
        [[[NSColor blackColor] colorWithAlphaComponent:0.62] setFill];
        [pill fill];
    }
    [attrStr drawWithRect:drawRect options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading];

    [NSGraphicsContext restoreGraphicsState];
    CGContextRelease(cg);

    [pipSubTex replaceRegion:MTLRegionMake2D(0, 0, (NSUInteger)pipW, (NSUInteger)pipH)
                 mipmapLevel:0
                   withBytes:buf.bytes
                 bytesPerRow:bpr];
    pipSubHasContent = YES;
}

#pragma mark - Speaker Tracking Snapshots

- (void)setSpeakerTrackingEnabled:(BOOL)enabled {
    atomic_store(&speakerTrackingEnabled, enabled);
    if (!enabled) {
        os_unfair_lock_lock(&snapshotLock);
        latestSnapshotData = nil;
        latestSnapshotWidth = 0;
        latestSnapshotHeight = 0;
        os_unfair_lock_unlock(&snapshotLock);
    } else {
        [self scheduleRender];
    }
}

- (BOOL)ensureLumaSampleTexture {
    if (!metalDevice) return NO;
    if (lumaSampleTex) return YES;
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                    width:16
                                                                                   height:9
                                                                                mipmapped:NO];
    desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModeShared;
    lumaSampleTex = [metalDevice newTextureWithDescriptor:desc];
    return lumaSampleTex != nil;
}

- (double)currentFrameAverageLuma {
    os_unfair_lock_lock(&lumaLock);
    double v = smoothedFrameLuma;
    os_unfair_lock_unlock(&lumaLock);
    return v;
}

- (BOOL)ensureSnapshotTexture {
    if (!metalDevice) return NO;
    if (snapshotTex) return YES;
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                    width:480
                                                                                   height:270
                                                                                mipmapped:NO];
    desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModeShared;
    snapshotTex = [metalDevice newTextureWithDescriptor:desc];
    return snapshotTex != nil;
}

- (nullable CGImageRef)copyCurrentVideoSnapshot {
    NSData *data = nil;
    int w = 0;
    int h = 0;
    os_unfair_lock_lock(&snapshotLock);
    data = latestSnapshotData;
    w = latestSnapshotWidth;
    h = latestSnapshotHeight;
    os_unfair_lock_unlock(&snapshotLock);

    if (!data || w <= 0 || h <= 0) return NULL;
    size_t bpr = (size_t)w * 4;
    if (data.length < bpr * (size_t)h) return NULL;

    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
    if (!provider) return NULL;
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!cs) {
        CGDataProviderRelease(provider);
        return NULL;
    }
    CGBitmapInfo bitmapInfo = kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst;
    CGImageRef image = CGImageCreate((size_t)w, (size_t)h, 8, 32, bpr, cs, bitmapInfo, provider, NULL, false, kCGRenderingIntentDefault);
    CGColorSpaceRelease(cs);
    CGDataProviderRelease(provider);
    return image;
}

#pragma mark - IOSurface Bridge

- (void)destroyIOSurfaceBridge {
    if (cglContext) {
        CGLSetCurrentContext(cglContext);
        if (ioFBO) { glDeleteFramebuffers(1, &ioFBO); ioFBO = 0; }
        if (ioGLTex) { glDeleteTextures(1, &ioGLTex); ioGLTex = 0; }
        CGLSetCurrentContext(NULL);
    }
    ioMetalTex = nil;
    if (ioSurface) {
        CFRelease(ioSurface);
        ioSurface = NULL;
    }
    surfaceWidth = 0;
    surfaceHeight = 0;
}

- (BOOL)ensureIOSurfaceWidth:(int)w height:(int)h {
    if (w <= 0 || h <= 0 || !cglContext || !metalDevice) return NO;
    if (ioSurface && ioFBO && ioMetalTex && surfaceWidth == w && surfaceHeight == h) return YES;

    [self destroyIOSurfaceBridge];

    size_t bytesPerElement = 8;
    size_t bytesPerRow = ((size_t)w * bytesPerElement + 15) & ~(size_t)15;
    size_t allocSize = bytesPerRow * (size_t)h;

    NSDictionary *props = @{
        (id)kIOSurfaceWidth: @(w),
        (id)kIOSurfaceHeight: @(h),
        (id)kIOSurfaceBytesPerElement: @(bytesPerElement),
        (id)kIOSurfaceBytesPerRow: @(bytesPerRow),
        (id)kIOSurfaceAllocSize: @(allocSize),
        (id)kIOSurfacePixelFormat: @(kDefusePixelFormat64RGBAHalf)
    };
    ioSurface = IOSurfaceCreate((__bridge CFDictionaryRef)props);
    if (!ioSurface) return NO;

    CGLSetCurrentContext(cglContext);
    glGenTextures(1, &ioGLTex);
    glBindTexture(GL_TEXTURE_RECTANGLE, ioGLTex);
    glTexParameteri(GL_TEXTURE_RECTANGLE, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_RECTANGLE, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_RECTANGLE, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_RECTANGLE, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);

    CGLError cglErr = CGLTexImageIOSurface2D(cglContext, GL_TEXTURE_RECTANGLE,
                                             GL_RGBA16F, w, h,
                                             GL_RGBA, GL_HALF_FLOAT,
                                             ioSurface, 0);
    if (cglErr != kCGLNoError) {
        cglErr = CGLTexImageIOSurface2D(cglContext, GL_TEXTURE_RECTANGLE,
                                        GL_RGBA, w, h,
                                        GL_RGBA, GL_HALF_FLOAT,
                                        ioSurface, 0);
    }

    glGenFramebuffers(1, &ioFBO);
    glBindFramebuffer(GL_FRAMEBUFFER, ioFBO);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_RECTANGLE, ioGLTex, 0);
    GLenum status = glCheckFramebufferStatus(GL_FRAMEBUFFER);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glBindTexture(GL_TEXTURE_RECTANGLE, 0);
    CGLSetCurrentContext(NULL);

    if (cglErr != kCGLNoError || status != GL_FRAMEBUFFER_COMPLETE) {
        NSLog(@"MovieView IOSurface FBO failed (cgl=%d, status=0x%x)", (int)cglErr, (unsigned)status);
        [self destroyIOSurfaceBridge];
        return NO;
    }

    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                    width:(NSUInteger)w
                                                                                   height:(NSUInteger)h
                                                                                mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModeShared;
    ioMetalTex = [metalDevice newTextureWithDescriptor:desc iosurface:ioSurface plane:0];
    if (!ioMetalTex) {
        [self destroyIOSurfaceBridge];
        return NO;
    }

    surfaceWidth = w;
    surfaceHeight = h;
    return YES;
}

#pragma mark - Playback Startup & Audio Routing

- (BOOL)start:(NSString *)path
      options:(NSDictionary<NSString *, NSString *> *)options
  audioDevice:(nullable NSString *)audioDevice
enableBitstream:(BOOL)enableBitstream {
    atomic_store(&shuttingDown, false);
    player = mpv_create();
    if (!player) return NO;

    for (NSString *key in options) {
        int result = mpv_set_option_string(player, key.UTF8String, options[key].UTF8String);
        if (result < 0) NSLog(@"Option %@: %s", key, mpv_error_string(result));
    }
    if (mpv_initialize(player) < 0) {
        mpv_terminate_destroy(player);
        player = NULL;
        return NO;
    }

    // Generalized CoreAudio, Apple Silicon Dolby Atmos HDMI bitstream (TrueHD MAT 2.0 768kHz / DD+ Atmos 192kHz),
    // and conflict-free USB/Thunderbolt DAC coreaudio_exclusive Integer Hog routing.
    BOOL wantExclusive = enableBitstream || [options[@"audio-exclusive"] isEqualToString:@"yes"];
    if (wantExclusive) {
        int count = [self read:@"audio-device-list/count"].intValue;
        NSString *exclusiveDevice = nil;
        for (int i = 0; i < count; ++i) {
            NSString *prefix = [NSString stringWithFormat:@"audio-device-list/%d/", i];
            NSString *name = [self read:[prefix stringByAppendingString:@"name"]];
            NSString *desc = [self read:[prefix stringByAppendingString:@"description"]];
            if (![name hasPrefix:@"coreaudio/"]) continue;
            if (audioDevice.length > 0 && ([desc isEqualToString:audioDevice] || [name containsString:audioDevice])) {
                exclusiveDevice = [name stringByReplacingCharactersInRange:NSMakeRange(0, 9)
                                                                withString:@"coreaudio_exclusive"];
                break;
            }
        }
        if (exclusiveDevice.length > 0) {
            mpv_set_property_string(player, "audio-device", exclusiveDevice.UTF8String);
        }
        mpv_set_property_string(player, "audio-exclusive", "yes");
        if (enableBitstream) {
            NSString *spdif = options[@"audio-spdif"];
            if (spdif.length == 0) spdif = @"ac3,eac3,truehd";
            mpv_set_property_string(player, "audio-spdif", spdif.UTF8String);
        } else {
            // Pure bit-perfect Integer PCM for USB/Thunderbolt DACs.
            mpv_set_property_string(player, "audio-spdif", "");
            mpv_set_property_string(player, "audio-format", "no");
        }
    } else if (audioDevice.length > 0) {
        int count = [self read:@"audio-device-list/count"].intValue;
        for (int i = 0; i < count; ++i) {
            NSString *prefix = [NSString stringWithFormat:@"audio-device-list/%d/", i];
            NSString *name = [self read:[prefix stringByAppendingString:@"name"]];
            NSString *desc = [self read:[prefix stringByAppendingString:@"description"]];
            if ([name hasPrefix:@"coreaudio/"] && ([desc isEqualToString:audioDevice] || [name containsString:audioDevice])) {
                mpv_set_property_string(player, "audio-device", name.UTF8String);
                break;
            }
        }
    }

    CGLPixelFormatAttribute attrs[] = {
        kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_3_2_Core,
        kCGLPFAAccelerated,
        kCGLPFAAllowOfflineRenderers,
        (CGLPixelFormatAttribute)0
    };
    CGLPixelFormatObj pix = NULL;
    GLint npix = 0;
    if (CGLChoosePixelFormat(attrs, &pix, &npix) != kCGLNoError || !pix) {
        return NO;
    }
    CGLError ctxErr = CGLCreateContext(pix, NULL, &cglContext);
    CGLDestroyPixelFormat(pix);
    if (ctxErr != kCGLNoError || !cglContext) return NO;

    CGLSetCurrentContext(cglContext);
    mpv_opengl_init_params gl = {.get_proc_address = lookupGLProc};
    mpv_render_param params[] = {
        {MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_OPENGL},
        {MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &gl},
        {0}
    };
    int result = mpv_render_context_create(&renderer, player, params);
    CGLSetCurrentContext(NULL);
    if (result < 0) return NO;

    mpv_render_context_set_update_callback(renderer, mpvRedrawCallback, (__bridge void *)self);
    [self send:@[@"loadfile", path]];
    return YES;
}

- (BOOL)tryStartGpuNext:(NSString *)path
                  options:(NSDictionary<NSString *, NSString *> *)options
              audioDevice:(nullable NSString *)audioDevice
          enableBitstream:(BOOL)enableBitstream {
    __block CAMetalLayer *vkTarget = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (!self->vkLayer) {
            CAMetalLayer *sub = [CAMetalLayer layer];
            sub.device = self->metalDevice;
            sub.pixelFormat = MTLPixelFormatRGBA16Float;
            sub.wantsExtendedDynamicRangeContent = YES;
            sub.frame = self.bounds;
            CGFloat sc = self.window.backingScaleFactor;
            sub.contentsScale = (sc > 0.0) ? sc : 2.0;
            [[self metalLayer] addSublayer:sub];
            self->vkLayer = sub;
        }
        vkTarget = self->vkLayer;
    });
    if (!vkTarget) return NO;

    atomic_store(&shuttingDown, false);
    player = mpv_create();
    if (!player) return NO;

    for (NSString *key in options) {
        if ([key isEqualToString:@"vo"] || [key isEqualToString:@"opengl-pbo"]) continue;
        mpv_set_option_string(player, key.UTF8String, options[key].UTF8String);
    }
    mpv_set_option_string(player, "vo", "gpu-next");
    mpv_set_option_string(player, "gpu-api", "vulkan");
    mpv_set_option_string(player, "gpu-context", "macvk");
    mpv_set_option_string(player, "target-colorspace-hint", "yes");
    int64_t widVal = (int64_t)(intptr_t)((__bridge void *)vkTarget);
    mpv_set_option(player, "wid", MPV_FORMAT_INT64, &widVal);

    if (mpv_initialize(player) < 0) {
        mpv_terminate_destroy(player);
        player = NULL;
        dispatch_sync(dispatch_get_main_queue(), ^{
            [self->vkLayer removeFromSuperlayer];
            self->vkLayer = nil;
        });
        return NO;
    }

    BOOL wantExclusive = enableBitstream || [options[@"audio-exclusive"] isEqualToString:@"yes"];
    if (wantExclusive) {
        int count = [self read:@"audio-device-list/count"].intValue;
        NSString *exclusiveDevice = nil;
        for (int i = 0; i < count; ++i) {
            NSString *prefix = [NSString stringWithFormat:@"audio-device-list/%d/", i];
            NSString *name = [self read:[prefix stringByAppendingString:@"name"]];
            NSString *desc = [self read:[prefix stringByAppendingString:@"description"]];
            if (![name hasPrefix:@"coreaudio/"]) continue;
            if (audioDevice.length > 0 && ([desc isEqualToString:audioDevice] || [name containsString:audioDevice])) {
                exclusiveDevice = [name stringByReplacingCharactersInRange:NSMakeRange(0, 9) withString:@"coreaudio_exclusive"];
                break;
            }
        }
        if (exclusiveDevice.length > 0) mpv_set_property_string(player, "audio-device", exclusiveDevice.UTF8String);
        mpv_set_property_string(player, "audio-exclusive", "yes");
        if (enableBitstream) {
            NSString *spdif = options[@"audio-spdif"];
            if (spdif.length == 0) spdif = @"ac3,eac3,truehd";
            mpv_set_property_string(player, "audio-spdif", spdif.UTF8String);
        } else {
            mpv_set_property_string(player, "audio-spdif", "");
            mpv_set_property_string(player, "audio-format", "no");
        }
    } else if (audioDevice.length > 0) {
        int count = [self read:@"audio-device-list/count"].intValue;
        for (int i = 0; i < count; ++i) {
            NSString *prefix = [NSString stringWithFormat:@"audio-device-list/%d/", i];
            NSString *name = [self read:[prefix stringByAppendingString:@"name"]];
            NSString *desc = [self read:[prefix stringByAppendingString:@"description"]];
            if ([name hasPrefix:@"coreaudio/"] && ([desc isEqualToString:audioDevice] || [name containsString:audioDevice])) {
                mpv_set_property_string(player, "audio-device", name.UTF8String);
                break;
            }
        }
    }

    gpuNextActive = YES;
    [self send:@[@"loadfile", path]];
    return YES;
}

- (void)start:(NSString *)path
      options:(NSDictionary<NSString *, NSString *> *)options
  audioDevice:(nullable NSString *)audioDevice
enableBitstream:(BOOL)enableBitstream
   useGpuNext:(BOOL)useGpuNext
   completion:(void (^)(BOOL ok, BOOL usingGpuNext))completion {
    NSString *pathCopy = [path copy];
    NSDictionary<NSString *, NSString *> *optsCopy = [options copy];
    NSString *devCopy = [audioDevice copy];
    dispatch_async(renderQueue, ^{
        if (atomic_load(&self->shuttingDown)) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(NO, NO);
            });
            return;
        }
        BOOL ok = NO;
        BOOL usedGpuNext = NO;
        if (useGpuNext) {
            ok = [self tryStartGpuNext:pathCopy options:optsCopy audioDevice:devCopy enableBitstream:enableBitstream];
            usedGpuNext = ok;
        }
        if (!ok) {
            ok = [self start:pathCopy options:optsCopy audioDevice:devCopy enableBitstream:enableBitstream];
            usedGpuNext = NO;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(ok && !atomic_load(&self->shuttingDown), usedGpuNext);
        });
    });
}

- (void)start:(NSString *)path
      options:(NSDictionary<NSString *, NSString *> *)options
  audioDevice:(nullable NSString *)audioDevice
enableBitstream:(BOOL)enableBitstream
   completion:(void (^)(BOOL ok))completion {
    NSString *pathCopy = [path copy];
    NSDictionary<NSString *, NSString *> *optsCopy = [options copy];
    NSString *devCopy = [audioDevice copy];
    dispatch_async(renderQueue, ^{
        if (atomic_load(&self->shuttingDown)) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(NO);
            });
            return;
        }
        BOOL ok = [self start:pathCopy options:optsCopy audioDevice:devCopy enableBitstream:enableBitstream];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(ok && !atomic_load(&self->shuttingDown));
        });
    });
}

#pragma mark - Metal Frame Composition

- (double)videoAspect {
    if (!player) return 0.0;
    double aspect = 0.0;
    if (mpv_get_property(player, "video-out-params/aspect", MPV_FORMAT_DOUBLE, &aspect) >= 0 && aspect > 0.2) {
        return aspect;
    }
    double dw = 0.0, dh = 0.0;
    if (mpv_get_property(player, "video-out-params/dw", MPV_FORMAT_DOUBLE, &dw) >= 0 &&
        mpv_get_property(player, "video-out-params/dh", MPV_FORMAT_DOUBLE, &dh) >= 0 &&
        dw > 0.0 && dh > 0.0) {
        return dw / dh;
    }
    return 0.0;
}

- (void)computeActiveVideoRectForWidth:(int)width height:(int)height outRect:(float[4])outRect {
    double osdW = 0.0, osdH = 0.0;
    double ml = 0.0, mr = 0.0, mt = 0.0, mb = 0.0;
    if (player &&
        mpv_get_property(player, "osd-dimensions/w", MPV_FORMAT_DOUBLE, &osdW) >= 0 &&
        mpv_get_property(player, "osd-dimensions/h", MPV_FORMAT_DOUBLE, &osdH) >= 0 &&
        osdW > 0.0 && osdH > 0.0 &&
        mpv_get_property(player, "osd-dimensions/ml", MPV_FORMAT_DOUBLE, &ml) >= 0 &&
        mpv_get_property(player, "osd-dimensions/mr", MPV_FORMAT_DOUBLE, &mr) >= 0 &&
        mpv_get_property(player, "osd-dimensions/mt", MPV_FORMAT_DOUBLE, &mt) >= 0 &&
        mpv_get_property(player, "osd-dimensions/mb", MPV_FORMAT_DOUBLE, &mb) >= 0) {
        double activeW = osdW - ml - mr;
        double activeH = osdH - mt - mb;
        if (activeW > 16.0 && activeH > 16.0) {
            double trimX = (ml > 1.0 || mr > 1.0) ? 2.5 : 0.0;
            double trimY = (mt > 1.0 || mb > 1.0) ? 2.5 : 0.0;
            double x = fmax(0.0, (ml + trimX) / osdW);
            double y = fmax(0.0, (mt + trimY) / osdH);
            double r = fmin(1.0, (osdW - mr - trimX) / osdW);
            double b = fmin(1.0, (osdH - mb - trimY) / osdH);
            if (r > x + 0.05 && b > y + 0.05) {
                outRect[0] = (float)x;
                outRect[1] = (float)y;
                outRect[2] = (float)(r - x);
                outRect[3] = (float)(b - y);
                return;
            }
        }
    }

    double va = [self videoAspect];
    double wa = (double)width / (double)height;
    float padX = 0.0f, padY = 0.0f;
    if (va > 0.2) {
        if (va > wa * 1.004) padY = (float)fmin(0.45, fmax(0.0, (1.0 - (wa / va)) * 0.5));
        else if (wa > va * 1.004) padX = (float)fmin(0.45, fmax(0.0, (1.0 - (va / wa)) * 0.5));
    }
    float trimX = (padX > 0.001f) ? (2.5f / (float)width) : 0.0f;
    float trimY = (padY > 0.001f) ? (2.5f / (float)height) : 0.0f;
    outRect[0] = padX + trimX;
    outRect[1] = padY + trimY;
    outRect[2] = fmaxf(0.05f, 1.0f - 2.0f * (padX + trimX));
    outRect[3] = fmaxf(0.05f, 1.0f - 2.0f * (padY + trimY));
}

- (void)renderNextFrameWithCompletion:(void (^)(void))completion {
    [self syncLayerMetrics];
    if (atomic_load(&shuttingDown) || gpuNextActive) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion();
        });
        return;
    }
    dispatch_async(renderQueue, ^{
        [self renderFrameOnRenderQueue];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion();
        });
    });
}

- (void)scheduleRender {
    if (atomic_load(&shuttingDown) || gpuNextActive) return;
    bool expected = false;
    if (!atomic_compare_exchange_strong(&renderPending, &expected, true)) {
        return;
    }
    dispatch_async(renderQueue, ^{
        atomic_store(&self->renderPending, false);
        [self renderFrameOnRenderQueue];
    });
}

- (void)encodePassWithCommandBuffer:(id<MTLCommandBuffer>)cmdBuf
                             target:(id<MTLTexture>)target
                           pipeline:(id<MTLRenderPipelineState>)pipeline
                               tex0:(id<MTLTexture>)t0
                               tex1:(nullable id<MTLTexture>)t1
                               tex2:(nullable id<MTLTexture>)t2
                           uniforms:(const AmbientUniforms *)uniforms {
    MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
    rpd.colorAttachments[0].texture = target;
    rpd.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;

    id<MTLRenderCommandEncoder> enc = [cmdBuf renderCommandEncoderWithDescriptor:rpd];
    [enc setRenderPipelineState:pipeline];
    [enc setFragmentSamplerState:linearSampler atIndex:0];
    [enc setFragmentTexture:t0 atIndex:0];
    if (t1) [enc setFragmentTexture:t1 atIndex:1];
    if (t2) [enc setFragmentTexture:t2 atIndex:2];
    if (uniforms) [enc setFragmentBytes:uniforms length:sizeof(AmbientUniforms) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
}

- (void)renderFrameOnRenderQueue {
    if (atomic_load(&shuttingDown) || gpuNextActive || !renderer || !cglContext || !commandQueue || !pipePassthrough) return;

    int width = cachedDrawableWidth;
    int height = cachedDrawableHeight;
    if (width <= 0 || height <= 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self syncLayerMetrics];
            [self scheduleRender];
        });
        return;
    }

    // Determine whether hardware Apple Silicon MetalFX (MTLFXSpatialScaler) should upscale this frame.
    int renderW = width;
    int renderH = height;
    BOOL isHDRFrame = (edrEnabled && (colorSpacePQ || hdrIsHLG));
    BOOL useMetalFX = NO;
    if (metalFXEnabled && metalFXAvailable && videoSourceWidth >= 320 && videoSourceHeight >= 180) {
        double scaleX = (double)width / (double)videoSourceWidth;
        double scaleY = (double)height / (double)videoSourceHeight;
        double scale = fmin(scaleX, scaleY);
        if (scale >= 1.15 && scale <= 4.0) {
            int candW = ((int)round((double)width / scale)) & ~1;
            int candH = ((int)round((double)height / scale)) & ~1;
            if (candW >= 320 && candH >= 180 && candW < width && candH < height &&
                [self ensureMetalFXInputW:candW inputH:candH outputW:width outputH:height isHDR:isHDRFrame]) {
                renderW = candW;
                renderH = candH;
                useMetalFX = YES;
            }
        }
    }

    if (atomic_load(&liveResizing) && ioSurface && ioFBO && ioMetalTex && surfaceWidth > 0 && surfaceHeight > 0) {
        renderW = surfaceWidth;
        renderH = surfaceHeight;
        useMetalFX = NO;
    } else if (![self ensureIOSurfaceWidth:renderW height:renderH]) {
        return;
    }

    CGLSetCurrentContext(cglContext);
    mpv_render_context_update(renderer);
    int flip = 0;
    mpv_opengl_fbo target = {.fbo = (int)ioFBO, .w = renderW, .h = renderH, .internal_format = GL_RGBA16F};
    mpv_render_param params[] = {
        {MPV_RENDER_PARAM_OPENGL_FBO, &target},
        {MPV_RENDER_PARAM_FLIP_Y, &flip},
        {0}
    };
    mpv_render_context_render(renderer, params);
    // Non-blocking submit: macOS IOSurface synchronizes GPU-side with Metal automatically,
    // avoiding CPU pipeline stalls on 4K 60fps HDR streams.
    glFlush();
    CGLSetCurrentContext(NULL);

    void (^activePiPHandler)(CVPixelBufferRef) = nil;
    os_unfair_lock_lock(&pipLock);
    activePiPHandler = pipFrameHandler;
    os_unfair_lock_unlock(&pipLock);

    CAMetalLayer *layer = [self metalLayer];
    @autoreleasepool {
        id<CAMetalDrawable> drawable = [layer nextDrawable];
        if (!drawable && !activePiPHandler) return;

        id<MTLCommandBuffer> cmdBuf = [commandQueue commandBuffer];
        if (!cmdBuf) return;

        id<MTLTexture> sourceTex = ioMetalTex;
        if (useMetalFX && spatialScaler && metalFXOutTex) {
            spatialScaler.colorTexture = ioMetalTex;
            spatialScaler.outputTexture = metalFXOutTex;
            spatialScaler.inputContentWidth = (NSUInteger)renderW;
            spatialScaler.inputContentHeight = (NSUInteger)renderH;
            [spatialScaler encodeToCommandBuffer:cmdBuf];
            sourceTex = metalFXOutTex;
        }

        float activeRect[4] = {0.0f, 0.0f, 1.0f, 1.0f};
        [self computeActiveVideoRectForWidth:width height:height outRect:activeRect];
        BOOL hasMargins = (activeRect[0] > 0.002f ||
                           activeRect[1] > 0.002f ||
                           (1.0f - (activeRect[0] + activeRect[2])) > 0.002f ||
                           (1.0f - (activeRect[1] + activeRect[3])) > 0.002f);

        BOOL useAmbient = ambientEnabled &&
                          hasMargins &&
                          pipeExtract && pipeBlur && pipeCompose &&
                          blurA1 && blurA2 && blurB1 && blurB2;

        AmbientUniforms u = {0};
        u.rect[0] = activeRect[0];
        u.rect[1] = activeRect[1];
        u.rect[2] = activeRect[2];
        u.rect[3] = activeRect[3];
        u.screenSize[0] = (float)width;
        u.screenSize[1] = (float)height;
        u.brightness = ambientBrightness;
        u.spread = ambientSpread;
        u.isHDR = isHDRFrame ? 1.0f : 0.0f;
        u.dynamicGain = dynamicSceneGain;
        u.shadowToeLift = shadowToeLift;

        if (drawable) {
        if (!useAmbient) {
            [self encodePassWithCommandBuffer:cmdBuf
                                       target:drawable.texture
                                     pipeline:pipePassthrough
                                         tex0:sourceTex
                                         tex1:nil
                                         tex2:nil
                                     uniforms:&u];
        } else {
            [self encodePassWithCommandBuffer:cmdBuf target:blurA1 pipeline:pipeExtract tex0:sourceTex tex1:nil tex2:nil uniforms:&u];

            id<MTLTexture> blurSeed = blurA1;
            if (pipeTemporalBlend && ambientHistA && ambientHistB) {
                double ambNow = CACurrentMediaTime();
                if (!ambientHistoryValid) {
                    u.temporalAlpha = 1.0f;
                } else {
                    double dt = fmax(0.001, fmin(0.25, ambNow - lastAmbientUpdateTime));
                    u.temporalAlpha = (float)(1.0 - exp(-dt / 0.40));
                }
                [self encodePassWithCommandBuffer:cmdBuf
                                           target:ambientHistB
                                         pipeline:pipeTemporalBlend
                                             tex0:ambientHistA
                                             tex1:blurA1
                                             tex2:nil
                                         uniforms:&u];
                id<MTLTexture> tmpHist = ambientHistA;
                ambientHistA = ambientHistB;
                ambientHistB = tmpHist;
                ambientHistoryValid = YES;
                lastAmbientUpdateTime = ambNow;
                blurSeed = ambientHistA;
            }

            for (int i = 0; i < 2; ++i) {
                id<MTLTexture> passIn = (i == 0) ? blurSeed : blurA1;
                u.step[0] = 1.0f / (float)blurA1.width; u.step[1] = 0.0f;
                [self encodePassWithCommandBuffer:cmdBuf target:blurA2 pipeline:pipeBlur tex0:passIn tex1:nil tex2:nil uniforms:&u];
                u.step[0] = 0.0f; u.step[1] = 1.0f / (float)blurA1.height;
                [self encodePassWithCommandBuffer:cmdBuf target:blurA1 pipeline:pipeBlur tex0:blurA2 tex1:nil tex2:nil uniforms:&u];
            }

            for (int i = 0; i < 3; ++i) {
                id<MTLTexture> src = (i == 0) ? blurA1 : blurB1;
                u.step[0] = 1.0f / (float)blurB1.width; u.step[1] = 0.0f;
                [self encodePassWithCommandBuffer:cmdBuf target:blurB2 pipeline:pipeBlur tex0:src tex1:nil tex2:nil uniforms:&u];
                u.step[0] = 0.0f; u.step[1] = 1.0f / (float)blurB1.height;
                [self encodePassWithCommandBuffer:cmdBuf target:blurB1 pipeline:pipeBlur tex0:blurB2 tex1:nil tex2:nil uniforms:&u];
            }

            [self encodePassWithCommandBuffer:cmdBuf
                                       target:drawable.texture
                                     pipeline:pipeCompose
                                         tex0:sourceTex
                                         tex1:blurA1
                                         tex2:blurB1
                                     uniforms:&u];
        }
        }

        // Capture downscaled active-picture BGRA8 snapshots at ~25 Hz (0.038 s) so CoreML LR-ASD
        // and Vision AV-Synchrony receive native 25 fps temporal mouth sequences.
        double now = CACurrentMediaTime();
        if (atomic_load(&speakerTrackingEnabled) &&
            pipeSnapshot &&
            !atomic_load(&snapshotInFlight) &&
            (now - lastSnapshotTime >= 0.038) &&
            [self ensureSnapshotTexture]) {
            [self encodePassWithCommandBuffer:cmdBuf
                                       target:snapshotTex
                                     pipeline:pipeSnapshot
                                         tex0:sourceTex
                                         tex1:nil
                                         tex2:nil
                                     uniforms:&u];
            lastSnapshotTime = now;
            atomic_store(&snapshotInFlight, true);
            id<MTLTexture> tex = snapshotTex;
            MovieView * __weak weakSelf = self;
            [cmdBuf addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull cb) {
                (void)cb;
                MovieView *strongSelf = weakSelf;
                if (!strongSelf) return;
                if (!atomic_load(&strongSelf->shuttingDown) && atomic_load(&strongSelf->speakerTrackingEnabled)) {
                    NSUInteger w = tex.width;
                    NSUInteger h = tex.height;
                    NSUInteger bpr = w * 4;
                    NSMutableData *buf = [NSMutableData dataWithLength:bpr * h];
                    if (buf) {
                        [tex getBytes:buf.mutableBytes
                          bytesPerRow:bpr
                           fromRegion:MTLRegionMake2D(0, 0, w, h)
                          mipmapLevel:0];
                        os_unfair_lock_lock(&strongSelf->snapshotLock);
                        strongSelf->latestSnapshotData = buf;
                        strongSelf->latestSnapshotWidth = (int)w;
                        strongSelf->latestSnapshotHeight = (int)h;
                        os_unfair_lock_unlock(&strongSelf->snapshotLock);
                    }
                }
                atomic_store(&strongSelf->snapshotInFlight, false);
            }];
        }

        if (atomic_load(&frameAnalysisEnabled) &&
            pipeSnapshot &&
            !atomic_load(&lumaSampleInFlight) &&
            (now - lastLumaSampleTime >= 0.33) &&
            [self ensureLumaSampleTexture]) {
            [self encodePassWithCommandBuffer:cmdBuf
                                       target:lumaSampleTex
                                     pipeline:pipeSnapshot
                                         tex0:sourceTex
                                         tex1:nil
                                         tex2:nil
                                     uniforms:&u];
            lastLumaSampleTime = now;
            atomic_store(&lumaSampleInFlight, true);
            id<MTLTexture> lTex = lumaSampleTex;
            MovieView * __weak weakLuma = self;
            [cmdBuf addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull cb) {
                (void)cb;
                MovieView *strongSelf = weakLuma;
                if (!strongSelf) return;
                if (!atomic_load(&strongSelf->shuttingDown)) {
                    uint8_t bytes[16 * 9 * 4];
                    [lTex getBytes:bytes bytesPerRow:16 * 4 fromRegion:MTLRegionMake2D(0, 0, 16, 9) mipmapLevel:0];
                    double sum = 0.0;
                    double chromaSum = 0.0;
                    for (int p = 0; p < 16 * 9; ++p) {
                        double b = bytes[p * 4] / 255.0;
                        double g = bytes[p * 4 + 1] / 255.0;
                        double r = bytes[p * 4 + 2] / 255.0;
                        sum += 0.2126 * r + 0.7152 * g + 0.0722 * b;
                        double mx = fmax(r, fmax(g, b));
                        double mn = fmin(r, fmin(g, b));
                        chromaSum += (mx - mn);
                    }
                    double avg = sum / (16.0 * 9.0);
                    double avgC = chromaSum / (16.0 * 9.0);
                    os_unfair_lock_lock(&strongSelf->lumaLock);
                    strongSelf->smoothedFrameLuma = (strongSelf->smoothedFrameLuma < 0.0)
                        ? avg
                        : (strongSelf->smoothedFrameLuma * 0.75 + avg * 0.25);
                    strongSelf->smoothedFrameChroma = (strongSelf->smoothedFrameChroma < 0.0)
                        ? avgC
                        : (strongSelf->smoothedFrameChroma * 0.80 + avgC * 0.20);
                    os_unfair_lock_unlock(&strongSelf->lumaLock);
                }
                atomic_store(&strongSelf->lumaSampleInFlight, false);
            }];
        }

        if (activePiPHandler && pipePiPCompose && [self ensurePiPBuffersForAspect:[self videoAspect]]) {
            [self updatePiPSubtitleTextureIfNeeded];
            CVPixelBufferRef pb = NULL;
            if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pipPool, &pb) == kCVReturnSuccess && pb) {
                CVMetalTextureRef cvTex = NULL;
                if (CVMetalTextureCacheCreateTextureFromImage(
                        kCFAllocatorDefault, pipTexCache, pb, NULL,
                        MTLPixelFormatBGRA8Unorm, (size_t)pipW, (size_t)pipH, 0, &cvTex) == kCVReturnSuccess && cvTex) {
                    id<MTLTexture> dstTex = CVMetalTextureGetTexture(cvTex);
                    id<MTLTexture> subTex = (pipSubHasContent && pipSubTex) ? pipSubTex : emptySubTex;
                    if (dstTex && subTex) {
                        [self encodePassWithCommandBuffer:cmdBuf
                                                   target:dstTex
                                                 pipeline:pipePiPCompose
                                                     tex0:sourceTex
                                                     tex1:subTex
                                                     tex2:nil
                                                 uniforms:&u];
                        [cmdBuf addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull cb) {
                            (void)cb;
                            CFRelease(cvTex);
                            activePiPHandler(pb);
                            CVPixelBufferRelease(pb);
                        }];
                    } else {
                        CFRelease(cvTex);
                        CVPixelBufferRelease(pb);
                    }
                } else {
                    CVPixelBufferRelease(pb);
                }
            }
        }

        if (drawable) {
            [cmdBuf presentDrawable:drawable];
        }
        [cmdBuf commit];
        if (renderer) {
            mpv_render_context_report_swap(renderer);
        }
    }
}

#pragma mark - mpv Property / Event Bridge & Shutdown

- (NSString *)read:(NSString *)key {
    if (!player) return @"";
    char *value = mpv_get_property_string(player, key.UTF8String);
    NSString *result = value ? [NSString stringWithUTF8String:value] : @"";
    mpv_free(value);
    return result ?: @"";
}

- (void)send:(NSArray<NSString *> *)arguments {
    if (!player) return;
    const char *args[arguments.count + 1];
    for (NSUInteger i = 0; i < arguments.count; ++i) args[i] = arguments[i].UTF8String;
    args[arguments.count] = NULL;
    mpv_command_async(player, 0, args);
}

- (NSString *)poll {
    if (!player) return @"";
    mpv_event *event = mpv_wait_event(player, 0);
    if (event->event_id == MPV_EVENT_NONE) return @"";
    if (event->event_id == MPV_EVENT_END_FILE) {
        mpv_event_end_file *end = event->data;
        if (end->reason == MPV_END_FILE_REASON_EOF) return @"eof";
        if (end->reason == MPV_END_FILE_REASON_ERROR) return @"error";
    }
    return @(mpv_event_name(event->event_id));
}

- (void)shutdown {
    atomic_store(&shuttingDown, true);
    [self stopDisplayLink];
    atomic_store(&speakerTrackingEnabled, false);
    os_unfair_lock_lock(&pipLock);
    pipFrameHandler = nil;
    os_unfair_lock_unlock(&pipLock);
    os_unfair_lock_lock(&snapshotLock);
    latestSnapshotData = nil;
    latestSnapshotWidth = 0;
    latestSnapshotHeight = 0;
    os_unfair_lock_unlock(&snapshotLock);
    if (renderQueue) {
        dispatch_sync(renderQueue, ^{
            if (self->renderer) {
                mpv_render_context_set_update_callback(self->renderer, NULL, NULL);
                if (self->cglContext) CGLSetCurrentContext(self->cglContext);
                mpv_render_context_free(self->renderer);
                self->renderer = NULL;
                CGLSetCurrentContext(NULL);
            }
            self->snapshotTex = nil;
            self->lumaSampleTex = nil;
            self->emptySubTex = nil;
            [self destroyPiPBuffers];
            if (self->pipTexCache) { CFRelease(self->pipTexCache); self->pipTexCache = NULL; }
            self->ambientHistA = nil;
            self->ambientHistB = nil;
            self->ambientHistoryValid = NO;
            self->spatialScaler = nil;
            self->metalFXOutTex = nil;
            [self destroyIOSurfaceBridge];
            if (self->cglContext) {
                CGLDestroyContext(self->cglContext);
                self->cglContext = NULL;
            }
            self->gpuNextActive = NO;
        });
    }
    if (vkLayer) {
        CALayer *oldVK = vkLayer;
        vkLayer = nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            [oldVK removeFromSuperlayer];
        });
    }
    if (player) {
        mpv_handle *old = player;
        player = NULL;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            mpv_terminate_destroy(old);
        });
    }
}

- (void)dealloc {
    [self shutdown];
}

@end