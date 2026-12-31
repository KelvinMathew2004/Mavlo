#import <Cocoa/Cocoa.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

/**
 * Native Metal-backed video surface for Mavlo.
 * Bridges libmpv's 16-bit half-float output via a zero-copy IOSurface into a
 * triple-buffered CAMetalLayer with real CAEDRMetadata (HDR10 / HDR10+ / DV RPU / HLG)
 * and GPU-accelerated Gaussian ambient glow.
 */
@interface MovieView : NSView

- (instancetype)init;

/// Initializes libmpv, configures CoreAudio / Dolby Atmos bitstream routing, and loads the media path.
- (BOOL)start:(NSString *)path
      options:(NSDictionary<NSString *, NSString *> *)options
  audioDevice:(nullable NSString *)audioDevice
enableBitstream:(BOOL)enableBitstream;

/// Asynchronous version of start: that runs libmpv + OpenGL context initialization off the main thread
/// so the UI loading animation never stalls on startup.
- (void)start:(NSString *)path
      options:(NSDictionary<NSString *, NSString *> *)options
  audioDevice:(nullable NSString *)audioDevice
enableBitstream:(BOOL)enableBitstream
   completion:(void (^)(BOOL ok))completion;

/// Updates live ambient glow toggle, brightness (0.0 - 2.0), and spread (0.15 - 2.0).
- (void)setAmbientEnabled:(BOOL)enabled brightness:(double)brightness spread:(double)spread;

/// Gates ambient fade-in from pure black until shaders & HDR color space settle.
- (void)setAmbientReady:(BOOL)ready;

/// Enables or disables macOS Extended Dynamic Range (EDR) output on the CAMetalLayer.
- (void)setEDREnabled:(BOOL)enabled;

/// Switches the Metal layer color space between ITUR_2100_PQ, Display P3, and sRGB.
- (void)setColorSpacePQ:(BOOL)pq wideGamut:(BOOL)wideGamut;

/// Passes mastering display luminance (nits) or HLG signaling into CAMetalLayer.EDRMetadata.
- (void)setHDRMetadataWithMinLuma:(double)minLuma
                          maxLuma:(double)maxLuma
                            isHLG:(BOOL)isHLG
    NS_SWIFT_NAME(setHDRMetadata(minLuma:maxLuma:isHLG:));

/// Passes full SMPTE ST 2086 mastering display primaries/luminance (24 bytes) and CTA 861.3
/// MaxCLL/MaxFALL (4 bytes) directly into Apple's CAEDRMetadata Display Engine.
- (void)setHDRMasteringDisplayInfo:(nullable NSData *)displayInfo
                  contentLightInfo:(nullable NSData *)contentInfo
                           minLuma:(double)minLuma
                           maxLuma:(double)maxLuma
                             isHLG:(BOOL)isHLG
    NS_SWIFT_NAME(setHDRMastering(displayInfo:contentInfo:minLuma:maxLuma:isHLG:));

/// Updates live scene-adaptive HDR10+ / Dolby Vision RPU luminance metadata & subtle Metal tone shaping.
- (void)setDynamicHDRMetadataWithMinLuma:(double)minLuma
                                 maxLuma:(double)maxLuma
                               scenePeak:(double)scenePeak
                             dynamicGain:(double)dynamicGain
                                   isHLG:(BOOL)isHLG
    NS_SWIFT_NAME(setDynamicHDRMetadata(minLuma:maxLuma:scenePeak:dynamicGain:isHLG:));

/// Enables or disables native Apple Silicon MetalFX (MTLFXSpatialScaler) hardware upscaling.
- (void)setMetalFXEnabled:(BOOL)enabled
              sourceWidth:(int)sourceWidth
             sourceHeight:(int)sourceHeight
    NS_SWIFT_NAME(setMetalFX(enabled:sourceWidth:sourceHeight:));

/// Enables or disables lightweight downscaled 25 Hz frame capture for CoreML / Vision speaker tracking.
- (void)setSpeakerTrackingEnabled:(BOOL)enabled;

/// Returns the latest downscaled active-picture BGRA8 video frame for CoreML / Vision face & lip analysis.
- (nullable CGImageRef)copyCurrentVideoSnapshot CF_RETURNS_RETAINED;

/// Dispatches an asynchronous mpv command array (e.g. @[@"cycle", @"pause"]).
- (void)send:(NSArray<NSString *> *)arguments;

/// Reads an mpv property as an NSString (returns @"" if unavailable).
- (NSString *)read:(NSString *)key;

/// Polls the next pending mpv event name without blocking (returns @"" if none).
- (NSString *)poll;

/// Asynchronous startup with optional libplacebo Vulkan (gpu-next) rendering for DV Profile 7 FEL.
- (void)start:(NSString *)path
      options:(NSDictionary<NSString *, NSString *> *)options
  audioDevice:(nullable NSString *)audioDevice
enableBitstream:(BOOL)enableBitstream
   useGpuNext:(BOOL)useGpuNext
   completion:(void (^)(BOOL ok, BOOL usingGpuNext))completion;

/// Returns the live measured display refresh rate (Hz) from CADisplayLink, or 0 if unavailable.
- (double)measuredDisplayFPS;

/// Returns the live smoothed active-picture average luminance (0.0 dark .. 1.0 bright), or -1 if unavailable.
- (double)currentFrameAverageLuma;

/// Applies a localized bottom 0..14% shadow-toe lift (0.0 off .. 0.06 max) for bright-room SDR projectors.
- (void)setShadowToeLift:(double)lift;

/// Returns smoothed active-frame chroma saturation (0.0 monochrome .. 1.0 vivid), or -1 if unavailable.
- (double)currentFrameAverageChroma;

/// Enables or disables 3Hz lightweight frame luminance/chroma sampling (only needed for HDR anti-glare or B&W check).
- (void)setFrameAnalysisEnabled:(BOOL)enabled;

/// Avoids IOSurface/FBO reallocation on every pixel during live PiP corner dragging for 120fps smooth resize.
- (void)setLiveResizing:(BOOL)resizing;

/// Pins macOS ProMotion CADisplayLink to an exact integer multiple of the movie's FPS (e.g. 24p -> 120Hz).
- (void)setPreferredVideoFPS:(double)fps;

/// Renders one fresh frame at the current view bounds and invokes completion on the main queue.
- (void)renderNextFrameWithCompletion:(void (^)(void))completion;

/// Streams cropped zero-copy GPU CVPixelBuffer frames for Apple's native AVPictureInPictureController.
- (double)videoAspect;
- (double)videoCanvasAspect;
- (double)piPPictureHeightFractionForAspect:(double)aspect NS_SWIFT_NAME(piPPictureHeightFraction(forAspect:));
- (void)setPiPFrameHandler:(nullable void (^)(CVPixelBufferRef pixelBuffer))handler;

/// Updates crisp CoreText subtitles composited onto native PiP frames (empty string clears).
- (void)setPiPSubtitleText:(NSString *)text italic:(BOOL)italic backdrop:(BOOL)backdrop fontDesign:(NSString *)fontDesign
                 fontScale:(double)fontScale position:(double)position pictureAspect:(double)pictureAspect;

/// Tears down the Metal/IOSurface bridge, render context, and mpv handle cleanly.
- (void)shutdown;

/// Atomically updates EDR, color space, and HDR mastering metadata in a single pass (zero flicker).
- (void)configureHDRWithEDR:(BOOL)edr
                         pq:(BOOL)pq
                  wideGamut:(BOOL)wide
                displayInfo:(nullable NSData *)displayInfo
                contentInfo:(nullable NSData *)contentInfo
                    minLuma:(double)minLuma
                    maxLuma:(double)maxLuma
                      isHLG:(BOOL)isHLG;

@end

NS_ASSUME_NONNULL_END