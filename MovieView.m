#ifndef GL_SILENCE_DEPRECATION
#define GL_SILENCE_DEPRECATION 1
#endif
#import "MovieView.h"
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

// OpenGL symbol resolver passed to mpv_render_context_create.
static void *lookupGLProc(void *ctx, const char *name) {
    (void)ctx;
    return dlsym(RTLD_DEFAULT, name);
}

@interface MovieView ()
- (void)scheduleRender;
@end

// libmpv invokes this from its render thread whenever a new frame is ready.
static void mpvRedrawCallback(void *ctx) {
    MovieView *view = (__bridge MovieView *)ctx;
    [view scheduleRender];
}

// Uniform payload shared by the Metal extract, blur, and composite shaders.
typedef struct {
    float rect[4];       // active movie rect in normalized [0..1] UV space (x, y, w, h)
    float step[2];       // separable Gaussian blur texel step
    float screenSize[2]; // output backing dimensions in pixels
    float brightness;    // ambient glow brightness multiplier
    float spread;        // ambient glow spread / falloff reach
    float isHDR;         // 1.0 when outputting PQ/HLG HDR EDR, 0.0 for SDR
    float pad;
} AmbientUniforms;

// Embedded Metal Shading Language (MSL) source for zero-copy passthrough & multi-pass ambient glow.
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
 "    float pad;\n"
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
 "fragment half4 fragPassthrough(VertexOut in [[stage_in]],\n"
 "                               texture2d<half> videoTex [[texture(0)]],\n"
 "                               sampler linearSamp [[sampler(0)]]) {\n"
 "    return half4(videoTex.sample(linearSamp, in.uv).rgb, half(1.0));\n"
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
 "        // Clamp 2 physical pixels inside the verified active video box so mpv's\n"
 "        // viewport edge filter can never bleed a 1-2px dark hairline at the seam.\n"
 "        float2 px = 2.0 / max(u.screenSize, float2(1.0));\n"
 "        float2 safeUV = clamp(in.uv, rectMin + px, rectMax - px);\n"
 "        return half4(videoTex.sample(linearSamp, safeUV).rgb, half(1.0));\n"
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
 "    // Keep PQ/HLG ambient glow restrained so letterbox bars stay subtle on XDR displays.\n"
 "    float hdrScale = (u.isHDR > 0.5) ? 0.65 : 1.0;\n"
 "    float3 col = max(glow, float3(0.0)) * u.brightness * hdrScale * fade;\n"
 "    float noise = fract(sin(dot(in.uv * u.screenSize, float2(12.9898, 78.233))) * 43758.5453) - 0.5;\n"
 "    col = max(col + noise / 512.0, float3(0.0));\n"
 "    if (u.isHDR < 0.5) col = min(col, float3(1.0));\n"
 "    return half4(half3(col), half(1.0));\n"
 "}\n";

@implementation MovieView {
    // libmpv state
    mpv_handle *player;
    mpv_render_context *renderer;

    // Offscreen OpenGL -> IOSurface zero-copy bridge
    CGLContextObj cglContext;
    GLuint ioFBO;
    GLuint ioGLTex;
    IOSurfaceRef ioSurface;
    int surfaceWidth;
    int surfaceHeight;

    // Native Metal presentation & Gaussian ambient glow pyramid
    id<MTLDevice> metalDevice;
    id<MTLCommandQueue> commandQueue;
    id<MTLRenderPipelineState> pipePassthrough;
    id<MTLRenderPipelineState> pipeExtract;
    id<MTLRenderPipelineState> pipeBlur;
    id<MTLRenderPipelineState> pipeCompose;
    id<MTLRenderPipelineState> pipeSnapshot;
    id<MTLSamplerState> linearSampler;
    id<MTLTexture> ioMetalTex;
    id<MTLTexture> blurA1;
    id<MTLTexture> blurA2;
    id<MTLTexture> blurB1;
    id<MTLTexture> blurB2;
    id<MTLTexture> snapshotTex;

    // Ambient glow parameters
    BOOL ambientEnabled;
    float ambientBrightness;
    float ambientSpread;

    // Color management & HDR10 / HLG EDR metadata
    BOOL edrEnabled;
    BOOL colorSpacePQ;
    BOOL wideGamut;
    double hdrMinLuma;
    double hdrMaxLuma;
    BOOL hdrIsHLG;

    // Dedicated serial render queue & atomic flags so Metal/OpenGL compilation and rendering
    // never block the Main Thread (keeps DefuseLoader animating smoothly at 120fps).
    dispatch_queue_t renderQueue;
    atomic_bool renderPending;
    atomic_bool shuttingDown;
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
    hdrMinLuma = 0.005;
    hdrMaxLuma = 1000.0;

    renderQueue = dispatch_queue_create("com.defuse.metal.render", DISPATCH_QUEUE_SERIAL);
    atomic_init(&renderPending, false);
    atomic_init(&shuttingDown, false);
    atomic_init(&speakerTrackingEnabled, false);
    atomic_init(&snapshotInFlight, false);
    lastSnapshotTime = 0.0;
    snapshotLock = OS_UNFAIR_LOCK_INIT;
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
    CGFloat scale = NSScreen.mainScreen.backingScaleFactor;
    layer.contentsScale = (scale > 0.0) ? scale : 2.0;

    [self updateLayerColorSpaceAndMetadata];
    // Compile Metal shader pipelines off the main thread so MovieView() returns immediately.
    dispatch_async(renderQueue, ^{
        [self setupMetalPipelines];
    });
    return self;
}

- (BOOL)isOpaque {
    return YES;
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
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

#pragma mark - Metal Pipeline Setup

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
}

#pragma mark - Color Space & EDR Metadata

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
            // For normalized ITUR_2100_PQ, 1.0 maps to 10,000 nits.
            float minL = (float)fmax(0.0, fmin(10.0, hdrMinLuma));
            float maxL = (float)fmax(100.0, fmin(10000.0, hdrMaxLuma));
            layer.EDRMetadata = [CAEDRMetadata HDR10MetadataWithMinLuminance:minL
                                                                maxLuminance:maxL
                                                          opticalOutputScale:10000.0f];
        } else {
            layer.EDRMetadata = nil;
        }
    }
}

- (void)setAmbientEnabled:(BOOL)enabled brightness:(double)brightness spread:(double)spread {
    float clampedB = (float)fmax(0.0, fmin(2.0, brightness));
    float clampedS = (float)fmax(0.15, fmin(2.0, spread));
    dispatch_async(renderQueue, ^{
        self->ambientEnabled = enabled;
        self->ambientBrightness = clampedB;
        self->ambientSpread = clampedS;
    });
    [self scheduleRender];
}

- (void)setEDREnabled:(BOOL)enabled {
    if (edrEnabled == enabled) return;
    edrEnabled = enabled;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateLayerColorSpaceAndMetadata];
        [self scheduleRender];
    });
}

- (void)setColorSpacePQ:(BOOL)pq wideGamut:(BOOL)wide {
    if (colorSpacePQ == pq && wideGamut == wide) return;
    colorSpacePQ = pq;
    wideGamut = wide;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateLayerColorSpaceAndMetadata];
        [self scheduleRender];
    });
}

- (void)setHDRMetadataWithMinLuma:(double)minLuma maxLuma:(double)maxLuma isHLG:(BOOL)isHLG {
    hdrMinLuma = minLuma;
    hdrMaxLuma = maxLuma;
    hdrIsHLG = isHLG;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateLayerColorSpaceAndMetadata];
    });
}

- (BOOL)ensureSnapshotTexture {
    if (snapshotTex) return YES;
    if (!metalDevice) return NO;
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                    width:480
                                                                                   height:270
                                                                                mipmapped:NO];
    desc.usage = MTLTextureUsageRenderTarget;
    desc.storageMode = MTLStorageModeShared;
    snapshotTex = [metalDevice newTextureWithDescriptor:desc];
    return snapshotTex != nil;
}

- (void)setSpeakerTrackingEnabled:(BOOL)enabled {
    atomic_store(&speakerTrackingEnabled, enabled);
    if (!enabled) {
        os_unfair_lock_lock(&snapshotLock);
        latestSnapshotData = nil;
        latestSnapshotWidth = 0;
        latestSnapshotHeight = 0;
        os_unfair_lock_unlock(&snapshotLock);
    }
}

- (nullable CGImageRef)copyCurrentVideoSnapshot {
    if (atomic_load(&shuttingDown) || !atomic_load(&speakerTrackingEnabled)) return NULL;
    NSData *data = nil;
    int w = 0, h = 0;
    os_unfair_lock_lock(&snapshotLock);
    data = latestSnapshotData;
    w = latestSnapshotWidth;
    h = latestSnapshotHeight;
    os_unfair_lock_unlock(&snapshotLock);
    if (!data || w <= 0 || h <= 0) return NULL;

    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
    if (!provider) return NULL;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGBitmapInfo info = (CGBitmapInfo)(kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
    CGImageRef img = CGImageCreate((size_t)w, (size_t)h, 8, 32, (size_t)w * 4,
                                   cs, info, provider, NULL, false, kCGRenderingIntentDefault);
    CGColorSpaceRelease(cs);
    CGDataProviderRelease(provider);
    return img;
}

#pragma mark - Zero-Copy 16-Bit IOSurface Bridge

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

    // Request true 16-bit half-float internal format first so HDR values are never clamped.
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
    if (mpv_initialize(player) < 0) return NO;

    // Generalized CoreAudio & Nov/Dec 2026 Apple Silicon Dolby Atmos HDMI bitstream routing.
    if (enableBitstream) {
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
        mpv_set_property_string(player, "audio-spdif", "ac3,dts,eac3,truehd,dts-hd");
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

    // Create offscreen OpenGL 3.2 Core context for zero-copy IOSurface rendering from libmpv.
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

- (void)start:(NSString *)path
      options:(NSDictionary<NSString *, NSString *> *)options
  audioDevice:(nullable NSString *)audioDevice
enableBitstream:(BOOL)enableBitstream
   completion:(void (^)(BOOL ok))completion {
    NSString *pathCopy = [path copy];
    NSDictionary<NSString *, NSString *> *optsCopy = [options copy];
    NSString *devCopy = [audioDevice copy];
    // Initialize libmpv + offscreen OpenGL context strictly on renderQueue so the UI thread never blocks.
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

/// Computes the exact pixel-accurate active video rectangle inside `ioSurface` using mpv's
/// `osd-dimensions` margins, trimming 2 physical pixels inward on padded edges so zero
/// dark hairline ever separates the cropped movie from the Metal ambient glow.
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

- (void)scheduleRender {
    if (atomic_load(&shuttingDown)) return;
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
    if (atomic_load(&shuttingDown) || !renderer || !cglContext || !commandQueue || !pipePassthrough) return;

    int width = cachedDrawableWidth;
    int height = cachedDrawableHeight;
    if (width <= 0 || height <= 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self syncLayerMetrics];
            [self scheduleRender];
        });
        return;
    }

    if (![self ensureIOSurfaceWidth:width height:height]) return;

    // 1. Render crisp mpv frame into the zero-copy 16-bit half-float IOSurface on renderQueue.
    CGLSetCurrentContext(cglContext);
    mpv_render_context_update(renderer);
    int flip = 0; // Top-down memory layout matches Metal texture coordinates directly.
    mpv_opengl_fbo target = {.fbo = (int)ioFBO, .w = width, .h = height, .internal_format = GL_RGBA16F};
    mpv_render_param params[] = {
        {MPV_RENDER_PARAM_OPENGL_FBO, &target},
        {MPV_RENDER_PARAM_FLIP_Y, &flip},
        {0}
    };
    mpv_render_context_render(renderer, params);
    glFinish();
    CGLSetCurrentContext(NULL);

    // 2. Composite to triple-buffered Metal CAMetalLayer (with Metal Gaussian ambient glow when letterboxed).
    CAMetalLayer *layer = [self metalLayer];
    @autoreleasepool {
        id<CAMetalDrawable> drawable = [layer nextDrawable];
        if (!drawable) return;

        id<MTLCommandBuffer> cmdBuf = [commandQueue commandBuffer];
        if (!cmdBuf) return;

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

        if (!useAmbient) {
            [self encodePassWithCommandBuffer:cmdBuf
                                       target:drawable.texture
                                     pipeline:pipePassthrough
                                         tex0:ioMetalTex
                                         tex1:nil
                                         tex2:nil
                                     uniforms:NULL];
        } else {
            AmbientUniforms u = {0};
            u.rect[0] = activeRect[0];
            u.rect[1] = activeRect[1];
            u.rect[2] = activeRect[2];
            u.rect[3] = activeRect[3];
            u.screenSize[0] = (float)width;
            u.screenSize[1] = (float)height;
            u.brightness = ambientBrightness;
            u.spread = ambientSpread;
            u.isHDR = (edrEnabled && (colorSpacePQ || hdrIsHLG)) ? 1.0f : 0.0f;

            // Extract active picture into near-blur level (192x108).
            [self encodePassWithCommandBuffer:cmdBuf target:blurA1 pipeline:pipeExtract tex0:ioMetalTex tex1:nil tex2:nil uniforms:&u];

            // 2 separable Gaussian passes at 192x108.
            for (int i = 0; i < 2; ++i) {
                u.step[0] = 1.0f / (float)blurA1.width; u.step[1] = 0.0f;
                [self encodePassWithCommandBuffer:cmdBuf target:blurA2 pipeline:pipeBlur tex0:blurA1 tex1:nil tex2:nil uniforms:&u];
                u.step[0] = 0.0f; u.step[1] = 1.0f / (float)blurA1.height;
                [self encodePassWithCommandBuffer:cmdBuf target:blurA1 pipeline:pipeBlur tex0:blurA2 tex1:nil tex2:nil uniforms:&u];
            }

            // Downsample to 64x36 and run 3 wide separable Gaussian passes.
            for (int i = 0; i < 3; ++i) {
                id<MTLTexture> src = (i == 0) ? blurA1 : blurB1;
                u.step[0] = 1.0f / (float)blurB1.width; u.step[1] = 0.0f;
                [self encodePassWithCommandBuffer:cmdBuf target:blurB2 pipeline:pipeBlur tex0:src tex1:nil tex2:nil uniforms:&u];
                u.step[0] = 0.0f; u.step[1] = 1.0f / (float)blurB1.height;
                [self encodePassWithCommandBuffer:cmdBuf target:blurB1 pipeline:pipeBlur tex0:blurB2 tex1:nil tex2:nil uniforms:&u];
            }

            // Final crisp movie + ambient glow composite.
            [self encodePassWithCommandBuffer:cmdBuf
                                       target:drawable.texture
                                     pipeline:pipeCompose
                                         tex0:ioMetalTex
                                         tex1:blurA1
                                         tex2:blurB1
                                     uniforms:&u];
        }

        // Optional lightweight 480x270 active-picture snapshot (~8 fps) when AI Speaker subtitles are active.
        double now = CACurrentMediaTime();
        if (atomic_load(&speakerTrackingEnabled) &&
            pipeSnapshot &&
            !atomic_load(&snapshotInFlight) &&
            (now - lastSnapshotTime >= 0.125) &&
            [self ensureSnapshotTexture]) {
            AmbientUniforms snapU = {0};
            snapU.rect[0] = activeRect[0];
            snapU.rect[1] = activeRect[1];
            snapU.rect[2] = activeRect[2];
            snapU.rect[3] = activeRect[3];
            [self encodePassWithCommandBuffer:cmdBuf
                                       target:snapshotTex
                                     pipeline:pipeSnapshot
                                         tex0:ioMetalTex
                                         tex1:nil
                                         tex2:nil
                                     uniforms:&snapU];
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

        [cmdBuf presentDrawable:drawable];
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
    atomic_store(&speakerTrackingEnabled, false);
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
            [self destroyIOSurfaceBridge];
            if (self->cglContext) {
                CGLDestroyContext(self->cglContext);
                self->cglContext = NULL;
            }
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