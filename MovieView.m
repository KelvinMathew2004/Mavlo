#import "MovieView.h"
#import <OpenGL/gl3.h>
#import <mpv/client.h>
#import <mpv/render_gl.h>
#import <dlfcn.h>
#import <math.h>

static void *lookup(void *ctx, const char *name) {
    return dlsym(RTLD_DEFAULT, name);
}

static void redraw(void *ctx) {
    MovieView *view = (__bridge MovieView *)ctx;
    dispatch_async(dispatch_get_main_queue(), ^{
        view.needsDisplay = YES;
    });
}

typedef struct {
    GLuint fbo;
    GLuint tex;
    int w;
    int h;
} GLTarget;

// Fullscreen triangle vertex shader (no vertex buffer required on Core Profile).
static const char *const kVertSrc =
"#version 150 core\n"
"out vec2 vUV;\n"
"void main() {\n"
"    vec2 p = vec2((gl_VertexID == 1) ? 3.0 : -1.0,\n"
"                  (gl_VertexID == 2) ? 3.0 : -1.0);\n"
"    vUV = p * 0.5 + 0.5;\n"
"    gl_Position = vec4(p, 0.0, 1.0);\n"
"}\n";

// 4-tap bilinear downsample that crops cleanly to the active video sub-rectangle.
static const char *const kDownsampleFrag =
"#version 150 core\n"
"in vec2 vUV;\n"
"out vec4 fragColor;\n"
"uniform sampler2D uTex;\n"
"uniform vec2 uSrcMin;\n"
"uniform vec2 uSrcMax;\n"
"uniform vec2 uTexel;\n"
"void main() {\n"
"    vec2 uv = mix(uSrcMin, uSrcMax, vUV);\n"
"    vec2 d = uTexel;\n"
"    vec3 c = 0.25 * (\n"
"        texture(uTex, clamp(uv + vec2(-d.x, -d.y), uSrcMin, uSrcMax)).rgb +\n"
"        texture(uTex, clamp(uv + vec2( d.x, -d.y), uSrcMin, uSrcMax)).rgb +\n"
"        texture(uTex, clamp(uv + vec2(-d.x,  d.y), uSrcMin, uSrcMax)).rgb +\n"
"        texture(uTex, clamp(uv + vec2( d.x,  d.y), uSrcMin, uSrcMax)).rgb\n"
"    );\n"
"    fragColor = vec4(c, 1.0);\n"
"}\n";

// Smooth separable 9-tap Gaussian blur pass.
static const char *const kBlurFrag =
"#version 150 core\n"
"in vec2 vUV;\n"
"out vec4 fragColor;\n"
"uniform sampler2D uTex;\n"
"uniform vec2 uDir;\n"
"void main() {\n"
"    const float w[5] = float[5](0.171585, 0.158390, 0.124588, 0.083528, 0.047701);\n"
"    vec2 lo = vec2(0.005);\n"
"    vec2 hi = vec2(0.995);\n"
"    vec3 sum = texture(uTex, clamp(vUV, lo, hi)).rgb * w[0];\n"
"    for (int i = 1; i <= 4; ++i) {\n"
"        vec2 off = uDir * float(i);\n"
"        sum += texture(uTex, clamp(vUV + off, lo, hi)).rgb * w[i];\n"
"        sum += texture(uTex, clamp(vUV - off, lo, hi)).rgb * w[i];\n"
"    }\n"
"    fragColor = vec4(sum, 1.0);\n"
"}\n";

// Final composite: crisp picture inside uRect, silky mirrored multi-level glow outside.
static const char *const kCompositeFrag =
"#version 150 core\n"
"in vec2 vUV;\n"
"out vec4 fragColor;\n"
"uniform sampler2D uVideo;\n"
"uniform sampler2D uGlowNear;\n"
"uniform sampler2D uGlowFar;\n"
"uniform vec4 uRect;\n"
"uniform float uBrightness;\n"
"uniform float uSpread;\n"
"uniform vec2 uRes;\n"
"void main() {\n"
"    if (vUV.x >= uRect.x && vUV.x <= uRect.z && vUV.y >= uRect.y && vUV.y <= uRect.w) {\n"
"        fragColor = vec4(texture(uVideo, vUV).rgb, 1.0);\n"
"        return;\n"
"    }\n"
"    float padL = uRect.x;\n"
"    float padR = 1.0 - uRect.z;\n"
"    float padB = uRect.y;\n"
"    float padT = 1.0 - uRect.w;\n"
"    float dx = 0.0;\n"
"    if (vUV.x < uRect.x && padL > 0.0005) dx = (uRect.x - vUV.x) / padL;\n"
"    else if (vUV.x > uRect.z && padR > 0.0005) dx = (vUV.x - uRect.z) / padR;\n"
"    float dy = 0.0;\n"
"    if (vUV.y < uRect.y && padB > 0.0005) dy = (uRect.y - vUV.y) / padB;\n"
"    else if (vUV.y > uRect.w && padT > 0.0005) dy = (vUV.y - uRect.w) / padT;\n"
"    float dist = clamp(max(dx, dy), 0.0, 1.0);\n"
"    vec2 local = (vUV - uRect.xy) / max(uRect.zw - uRect.xy, vec2(0.0001));\n"
"    vec2 m = local;\n"
"    if (m.x < 0.0) m.x = -m.x * 0.55;\n"
"    else if (m.x > 1.0) m.x = 1.0 - (m.x - 1.0) * 0.55;\n"
"    if (m.y < 0.0) m.y = -m.y * 0.55;\n"
"    else if (m.y > 1.0) m.y = 1.0 - (m.y - 1.0) * 0.55;\n"
"    m = clamp(m, vec2(0.02), vec2(0.98));\n"
"    float blurMix = clamp(0.25 + dist * (0.55 + 0.35 * uSpread), 0.0, 1.0);\n"
"    vec3 glow = mix(texture(uGlowNear, m).rgb, texture(uGlowFar, m).rgb, blurMix);\n"
"    float luma = dot(glow, vec3(0.2126, 0.7152, 0.0722));\n"
"    glow = mix(vec3(luma), glow, 1.18);\n"
"    float reach = max(0.18, uSpread * 0.92);\n"
"    float fade = exp(-pow(max(dist / reach, 0.0001), 1.55) * 1.45);\n"
"    vec3 col = max(glow, vec3(0.0)) * uBrightness * fade;\n"
"    float noise = fract(sin(dot(vUV * uRes, vec2(12.9898, 78.233))) * 43758.5453) - 0.5;\n"
"    col = clamp(col + noise / 255.0, 0.0, 1.0);\n"
"    fragColor = vec4(col, 1.0);\n"
"}\n";

@implementation MovieView {
    mpv_handle *player;
    mpv_render_context *renderer;

    BOOL ambientEnabled;
    double ambientBrightness;
    double ambientSpread;

    BOOL glReady;
    BOOL glFailed;
    GLuint vao;
    GLuint progDownsample;
    GLuint progBlur;
    GLuint progComposite;

    GLint locDownTex, locDownMin, locDownMax, locDownTexel;
    GLint locBlurTex, locBlurDir;
    GLint locCompVideo, locCompNear, locCompFar, locCompRect, locCompBright, locCompSpread, locCompRes;

    GLTarget videoTarget;
    GLTarget pyrA;   // 192x108 downsample
    GLTarget pyrB;   // 96x54 blur ping
    GLTarget pyrB2;  // 96x54 blur pong (uGlowNear)
    GLTarget pyrC;   // 48x27 blur ping
    GLTarget pyrC2;  // 48x27 blur pong (uGlowFar)
}

- (instancetype)init {
    NSOpenGLPixelFormatAttribute attributes[] = {
        NSOpenGLPFAOpenGLProfile, NSOpenGLProfileVersion3_2Core,
        NSOpenGLPFAAccelerated, NSOpenGLPFADoubleBuffer, 0
    };
    NSOpenGLPixelFormat *format = [[NSOpenGLPixelFormat alloc] initWithAttributes:attributes];
    self = [super initWithFrame:NSMakeRect(0, 0, 960, 540) pixelFormat:format];
    self.wantsBestResolutionOpenGLSurface = YES;
    self.wantsLayer = YES;
    ambientEnabled = YES;
    ambientBrightness = 0.75;
    ambientSpread = 0.95;
    return self;
}

- (void)setAmbientEnabled:(BOOL)enabled brightness:(double)brightness spread:(double)spread {
    ambientEnabled = enabled;
    ambientBrightness = fmax(0.0, fmin(2.0, brightness));
    ambientSpread = fmax(0.15, fmin(2.0, spread));
    dispatch_async(dispatch_get_main_queue(), ^{
        self.needsDisplay = YES;
    });
}

- (GLuint)compileShader:(GLenum)type source:(const char *)src {
    GLuint shader = glCreateShader(type);
    glShaderSource(shader, 1, &src, NULL);
    glCompileShader(shader);
    GLint ok = 0;
    glGetShaderiv(shader, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[512];
        glGetShaderInfoLog(shader, sizeof(log), NULL, log);
        NSLog(@"Defuse ambient shader error: %s", log);
        glDeleteShader(shader);
        return 0;
    }
    return shader;
}

- (GLuint)linkProgramWithFrag:(const char *)fragSrc {
    GLuint vs = [self compileShader:GL_VERTEX_SHADER source:kVertSrc];
    GLuint fs = [self compileShader:GL_FRAGMENT_SHADER source:fragSrc];
    if (!vs || !fs) {
        if (vs) glDeleteShader(vs);
        if (fs) glDeleteShader(fs);
        return 0;
    }
    GLuint prog = glCreateProgram();
    glAttachShader(prog, vs);
    glAttachShader(prog, fs);
    glLinkProgram(prog);
    glDeleteShader(vs);
    glDeleteShader(fs);
    GLint ok = 0;
    glGetProgramiv(prog, GL_LINK_STATUS, &ok);
    if (!ok) {
        char log[512];
        glGetProgramInfoLog(prog, sizeof(log), NULL, log);
        NSLog(@"Defuse ambient link error: %s", log);
        glDeleteProgram(prog);
        return 0;
    }
    return prog;
}

- (void)destroyTarget:(GLTarget *)t {
    if (t->fbo) { glDeleteFramebuffers(1, &t->fbo); t->fbo = 0; }
    if (t->tex) { glDeleteTextures(1, &t->tex); t->tex = 0; }
    t->w = 0;
    t->h = 0;
}

- (BOOL)ensureTarget:(GLTarget *)t width:(int)w height:(int)h halfFloat:(BOOL)halfFloat {
    if (w < 1 || h < 1) return NO;
    if (t->fbo && t->tex && t->w == w && t->h == h) return YES;
    [self destroyTarget:t];

    glGenTextures(1, &t->tex);
    glBindTexture(GL_TEXTURE_2D, t->tex);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glTexImage2D(GL_TEXTURE_2D, 0, halfFloat ? GL_RGBA16F : GL_RGBA8,
                 w, h, 0, GL_RGBA, halfFloat ? GL_HALF_FLOAT : GL_UNSIGNED_BYTE, NULL);

    glGenFramebuffers(1, &t->fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, t->fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, t->tex, 0);

    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
        if (halfFloat) {
            glBindTexture(GL_TEXTURE_2D, t->tex);
            glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, w, h, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
            if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
                [self destroyTarget:t];
                return NO;
            }
        } else {
            [self destroyTarget:t];
            return NO;
        }
    }
    t->w = w;
    t->h = h;
    return YES;
}

- (BOOL)ensurePipeline {
    if (glReady) return YES;
    if (glFailed) return NO;

    glGenVertexArrays(1, &vao);
    progDownsample = [self linkProgramWithFrag:kDownsampleFrag];
    progBlur = [self linkProgramWithFrag:kBlurFrag];
    progComposite = [self linkProgramWithFrag:kCompositeFrag];

    if (!vao || !progDownsample || !progBlur || !progComposite) {
        glFailed = YES;
        [self destroyGLResources];
        return NO;
    }

    locDownTex = glGetUniformLocation(progDownsample, "uTex");
    locDownMin = glGetUniformLocation(progDownsample, "uSrcMin");
    locDownMax = glGetUniformLocation(progDownsample, "uSrcMax");
    locDownTexel = glGetUniformLocation(progDownsample, "uTexel");

    locBlurTex = glGetUniformLocation(progBlur, "uTex");
    locBlurDir = glGetUniformLocation(progBlur, "uDir");

    locCompVideo = glGetUniformLocation(progComposite, "uVideo");
    locCompNear = glGetUniformLocation(progComposite, "uGlowNear");
    locCompFar = glGetUniformLocation(progComposite, "uGlowFar");
    locCompRect = glGetUniformLocation(progComposite, "uRect");
    locCompBright = glGetUniformLocation(progComposite, "uBrightness");
    locCompSpread = glGetUniformLocation(progComposite, "uSpread");
    locCompRes = glGetUniformLocation(progComposite, "uRes");

    BOOL ok = [self ensureTarget:&pyrA  width:192 height:108 halfFloat:YES]
           && [self ensureTarget:&pyrB  width:96  height:54  halfFloat:YES]
           && [self ensureTarget:&pyrB2 width:96  height:54  halfFloat:YES]
           && [self ensureTarget:&pyrC  width:48  height:27  halfFloat:YES]
           && [self ensureTarget:&pyrC2 width:48  height:27  halfFloat:YES];
    if (!ok) {
        glFailed = YES;
        [self destroyGLResources];
        return NO;
    }

    glReady = YES;
    return YES;
}

- (void)destroyGLResources {
    [self destroyTarget:&videoTarget];
    [self destroyTarget:&pyrA];
    [self destroyTarget:&pyrB];
    [self destroyTarget:&pyrB2];
    [self destroyTarget:&pyrC];
    [self destroyTarget:&pyrC2];
    if (progDownsample) { glDeleteProgram(progDownsample); progDownsample = 0; }
    if (progBlur) { glDeleteProgram(progBlur); progBlur = 0; }
    if (progComposite) { glDeleteProgram(progComposite); progComposite = 0; }
    if (vao) { glDeleteVertexArrays(1, &vao); vao = 0; }
    glReady = NO;
}

- (double)videoAspectRatio {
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

- (void)runDownsampleFrom:(GLuint)srcTex srcW:(int)srcW srcH:(int)srcH
                     minU:(float)minU minV:(float)minV maxU:(float)maxU maxV:(float)maxV
                       to:(GLTarget *)dst {
    glBindFramebuffer(GL_FRAMEBUFFER, dst->fbo);
    glViewport(0, 0, dst->w, dst->h);
    glUseProgram(progDownsample);
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, srcTex);
    glUniform1i(locDownTex, 0);
    glUniform2f(locDownMin, minU, minV);
    glUniform2f(locDownMax, maxU, maxV);
    glUniform2f(locDownTexel, 1.0f / (float)srcW, 1.0f / (float)srcH);
    glDrawArrays(GL_TRIANGLES, 0, 3);
}

- (void)runBlurFrom:(GLTarget *)src to:(GLTarget *)dst dirX:(float)dx dirY:(float)dy {
    glBindFramebuffer(GL_FRAMEBUFFER, dst->fbo);
    glViewport(0, 0, dst->w, dst->h);
    glUseProgram(progBlur);
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, src->tex);
    glUniform1i(locBlurTex, 0);
    glUniform2f(locBlurDir, dx / (float)src->w, dy / (float)src->h);
    glDrawArrays(GL_TRIANGLES, 0, 3);
}

- (BOOL)start:(NSString *)path options:(NSDictionary<NSString *, NSString *> *)options {
    player = mpv_create();
    if (!player) return NO;
    for (NSString *key in options) {
        int result = mpv_set_option_string(player, key.UTF8String, options[key].UTF8String);
        if (result < 0) NSLog(@"Option %@: %s", key, mpv_error_string(result));
    }
    if (mpv_initialize(player) < 0) return NO;
    if (![NSUserDefaults.standardUserDefaults boolForKey:@"pcm"]) {
        NSString *output = [NSUserDefaults.standardUserDefaults stringForKey:@"hdmiName"];
        if (!output.length) output = @"EPSON PJ";
        int count = [self read:@"audio-device-list/count"].intValue;
        for (int i = 0; i < count; ++i) {
            NSString *prefix = [NSString stringWithFormat:@"audio-device-list/%d/", i];
            NSString *name = [self read:[prefix stringByAppendingString:@"name"]];
            NSString *desc = [self read:[prefix stringByAppendingString:@"description"]];
            if ([desc isEqualToString:output] && [name hasPrefix:@"coreaudio/"]) {
                NSString *device = [name stringByReplacingCharactersInRange:NSMakeRange(0, 9)
                                                                 withString:@"coreaudio_exclusive"];
                mpv_set_property_string(player, "audio-device", device.UTF8String);
                mpv_set_property_string(player, "audio-spdif", "ac3,dts,eac3,truehd");
                break;
            }
        }
    }
    [self.openGLContext makeCurrentContext];
    mpv_opengl_init_params gl = {.get_proc_address = lookup};
    mpv_render_param params[] = {
        {MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_OPENGL},
        {MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &gl}, {0}
    };
    int result = mpv_render_context_create(&renderer, player, params);
    [NSOpenGLContext clearCurrentContext];
    if (result < 0) return NO;
    mpv_render_context_set_update_callback(renderer, redraw, (__bridge void *)self);
    [self send:@[@"loadfile", path]];
    return YES;
}

- (void)drawRect:(NSRect)rect {
    if (!renderer) return;
    [self.openGLContext makeCurrentContext];
    NSSize size = [self convertSizeToBacking:self.bounds.size];
    int backingW = (int)llround(size.width);
    int backingH = (int)llround(size.height);
    if (backingW < 1 || backingH < 1) return;

    GLint defaultFBO = 0;
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &defaultFBO);
    int flip = 1;

    // Determine whether letterbox/pillarbox margins exist for ambient glow.
    double va = ambientEnabled ? [self videoAspectRatio] : 0.0;
    double wa = (double)backingW / (double)backingH;
    float padX = 0.0f;
    float padY = 0.0f;
    if (va > 0.2) {
        if (va > wa * 1.004) {
            padY = (float)fmax(0.0, fmin(0.45, (1.0 - (wa / va)) * 0.5));
        } else if (wa > va * 1.004) {
            padX = (float)fmax(0.0, fmin(0.45, (1.0 - (va / wa)) * 0.5));
        }
    }

    BOOL useAmbient = ambientEnabled && (padX > 0.002f || padY > 0.002f)
        && [self ensurePipeline]
        && [self ensureTarget:&videoTarget width:backingW height:backingH halfFloat:NO];

    if (!useAmbient) {
        mpv_opengl_fbo target = {.fbo = defaultFBO, .w = backingW, .h = backingH};
        mpv_render_param params[] = {
            {MPV_RENDER_PARAM_OPENGL_FBO, &target},
            {MPV_RENDER_PARAM_FLIP_Y, &flip}, {0}
        };
        mpv_render_context_update(renderer);
        mpv_render_context_render(renderer, params);
        [self.openGLContext flushBuffer];
        return;
    }

    // 1. Render crisp mpv frame into offscreen videoTarget (keepaspect=yes prevents any stretching).
    mpv_opengl_fbo offscreen = {.fbo = (int)videoTarget.fbo, .w = backingW, .h = backingH};
    mpv_render_param params[] = {
        {MPV_RENDER_PARAM_OPENGL_FBO, &offscreen},
        {MPV_RENDER_PARAM_FLIP_Y, &flip}, {0}
    };
    mpv_render_context_update(renderer);
    mpv_render_context_render(renderer, params);

    // 2. Build silky multi-pass Gaussian blur pyramid from the active picture only.
    glDisable(GL_SCISSOR_TEST);
    glDisable(GL_DEPTH_TEST);
    glDisable(GL_BLEND);
    glDisable(GL_CULL_FACE);
    glBindVertexArray(vao);

    // Inset 2 physical backing pixels on padded axes so residual matte ringing never bleeds into the glow.
    float insetX = (padX > 0.002f) ? (2.0f / (float)backingW) : 0.0f;
    float insetY = (padY > 0.002f) ? (2.0f / (float)backingH) : 0.0f;
    float minU = padX + insetX;
    float maxU = 1.0f - padX - insetX;
    float minV = padY + insetY;
    float maxV = 1.0f - padY - insetY;

    // Downsample active video -> 192x108 -> 96x54, then smooth separable Gaussian blur.
    [self runDownsampleFrom:videoTarget.tex srcW:backingW srcH:backingH
                       minU:minU minV:minV maxU:maxU maxV:maxV to:&pyrA];
    [self runDownsampleFrom:pyrA.tex srcW:pyrA.w srcH:pyrA.h
                       minU:0.0f minV:0.0f maxU:1.0f maxV:1.0f to:&pyrB2];

    float blurScale = (float)(0.85 + 0.55 * ambientSpread);
    [self runBlurFrom:&pyrB2 to:&pyrB  dirX:1.35f * blurScale dirY:0.0f];
    [self runBlurFrom:&pyrB  to:&pyrB2 dirX:0.0f dirY:1.35f * blurScale];

    // Downsample 96x54 -> 48x27 and run two wide Gaussian passes for velvety far-field glow.
    [self runDownsampleFrom:pyrB2.tex srcW:pyrB2.w srcH:pyrB2.h
                       minU:0.0f minV:0.0f maxU:1.0f maxV:1.0f to:&pyrC2];
    [self runBlurFrom:&pyrC2 to:&pyrC  dirX:1.50f * blurScale dirY:0.0f];
    [self runBlurFrom:&pyrC  to:&pyrC2 dirX:0.0f dirY:1.50f * blurScale];
    [self runBlurFrom:&pyrC2 to:&pyrC  dirX:1.75f * blurScale dirY:0.0f];
    [self runBlurFrom:&pyrC  to:&pyrC2 dirX:0.0f dirY:1.75f * blurScale];

    // 3. Composite crisp active video + smooth ambient glow into the display framebuffer.
    glBindFramebuffer(GL_FRAMEBUFFER, defaultFBO);
    glViewport(0, 0, backingW, backingH);
    glUseProgram(progComposite);

    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, videoTarget.tex);
    glUniform1i(locCompVideo, 0);

    glActiveTexture(GL_TEXTURE1);
    glBindTexture(GL_TEXTURE_2D, pyrB2.tex);
    glUniform1i(locCompNear, 1);

    glActiveTexture(GL_TEXTURE2);
    glBindTexture(GL_TEXTURE_2D, pyrC2.tex);
    glUniform1i(locCompFar, 2);

    glUniform4f(locCompRect, minU, minV, maxU, maxV);
    glUniform1f(locCompBright, (float)ambientBrightness);
    glUniform1f(locCompSpread, (float)ambientSpread);
    glUniform2f(locCompRes, (float)backingW, (float)backingH);
    glDrawArrays(GL_TRIANGLES, 0, 3);

    glActiveTexture(GL_TEXTURE0);
    glBindVertexArray(0);
    glUseProgram(0);
    [self.openGLContext flushBuffer];
}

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
    [self.openGLContext makeCurrentContext];
    if (renderer) {
        mpv_render_context_set_update_callback(renderer, NULL, NULL);
        mpv_render_context_free(renderer);
        renderer = NULL;
    }
    [self destroyGLResources];
    [NSOpenGLContext clearCurrentContext];
    if (player) {
        mpv_handle *old = player;
        player = NULL;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            mpv_terminate_destroy(old);
        });
    }
}

@end