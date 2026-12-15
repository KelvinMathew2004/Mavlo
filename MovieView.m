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

static const char *kQuadVert =
"#version 150 core\n"
"out vec2 vUV;\n"
"void main() {\n"
"    vec2 p = vec2((gl_VertexID == 1) ? 3.0 : -1.0, (gl_VertexID == 2) ? 3.0 : -1.0);\n"
"    vUV = p * 0.5 + 0.5;\n"
"    gl_Position = vec4(p, 0.0, 1.0);\n"
"}\n";

// Crops the active movie rectangle from the mpv offscreen frame and downsamples it into the blur pyramid.
static const char *kExtractFrag =
"#version 150 core\n"
"in vec2 vUV;\n"
"out vec4 fragColor;\n"
"uniform sampler2D uTex;\n"
"uniform vec4 uRect;\n"
"void main() {\n"
"    vec2 uv = uRect.xy + clamp(vUV, vec2(0.008), vec2(0.992)) * uRect.zw;\n"
"    fragColor = texture(uTex, uv);\n"
"}\n";

// Separable 9-tap Gaussian blur pass (run H+V across multiple mip levels for a velvety, streak-free glow).
static const char *kBlurFrag =
"#version 150 core\n"
"in vec2 vUV;\n"
"out vec4 fragColor;\n"
"uniform sampler2D uTex;\n"
"uniform vec2 uStep;\n"
"void main() {\n"
"    vec3 sum = texture(uTex, vUV).rgb * 0.227027027;\n"
"    sum += (texture(uTex, clamp(vUV + uStep * 1.38461538, 0.002, 0.998)).rgb +\n"
"            texture(uTex, clamp(vUV - uStep * 1.38461538, 0.002, 0.998)).rgb) * 0.316216216;\n"
"    sum += (texture(uTex, clamp(vUV + uStep * 3.23076923, 0.002, 0.998)).rgb +\n"
"            texture(uTex, clamp(vUV - uStep * 3.23076923, 0.002, 0.998)).rgb) * 0.070270270;\n"
"    fragColor = vec4(sum, 1.0);\n"
"}\n";

// Composites crisp movie inside the active rectangle and smooth multi-level ambient glow into the letterbox bars.
static const char *kComposeFrag =
"#version 150 core\n"
"in vec2 vUV;\n"
"out vec4 fragColor;\n"
"uniform sampler2D uVideo;\n"
"uniform sampler2D uBlurNear;\n"
"uniform sampler2D uBlurFar;\n"
"uniform vec4 uRect;\n"
"uniform float uBrightness;\n"
"uniform float uSpread;\n"
"uniform vec2 uScreenSize;\n"
"void main() {\n"
"    vec2 rel = (vUV - uRect.xy) / max(uRect.zw, vec2(0.0001));\n"
"    if (rel.x >= 0.0 && rel.x <= 1.0 && rel.y >= 0.0 && rel.y <= 1.0) {\n"
"        vec2 px = 1.5 / max(uScreenSize, vec2(1.0));\n"
"        vec2 safeUV = clamp(vUV, uRect.xy + px, uRect.xy + uRect.zw - px);\n"
"        fragColor = vec4(texture(uVideo, safeUV).rgb, 1.0);\n"
"        return;\n"
"    }\n"
"    float padX = uRect.x;\n"
"    float padY = uRect.y;\n"
"    float dx = (padX > 0.0005)\n"
"        ? ((vUV.x < padX) ? (padX - vUV.x) / padX : max(0.0, vUV.x - (1.0 - padX)) / padX)\n"
"        : 0.0;\n"
"    float dy = (padY > 0.0005)\n"
"        ? ((vUV.y < padY) ? (padY - vUV.y) / padY : max(0.0, vUV.y - (1.0 - padY)) / padY)\n"
"        : 0.0;\n"
"    float dist = max(dx, dy);\n"
"    vec2 m = rel;\n"
"    if (m.x < 0.0) m.x = -m.x * 0.55;\n"
"    else if (m.x > 1.0) m.x = 1.0 - (m.x - 1.0) * 0.55;\n"
"    if (m.y < 0.0) m.y = -m.y * 0.55;\n"
"    else if (m.y > 1.0) m.y = 1.0 - (m.y - 1.0) * 0.55;\n"
"    m = clamp(m, vec2(0.015), vec2(0.985));\n"
"    vec3 nearCol = texture(uBlurNear, m).rgb;\n"
"    vec3 farCol  = texture(uBlurFar,  m).rgb;\n"
"    float blend = clamp(dist * 1.15 + 0.25 * uSpread, 0.0, 1.0);\n"
"    vec3 glow = mix(nearCol, farCol, blend);\n"
"    float luma = dot(glow, vec3(0.2126, 0.7152, 0.0722));\n"
"    glow = mix(vec3(luma), glow, 1.16);\n"
"    float reach = max(0.22, uSpread * 0.92);\n"
"    float fade = exp(-pow(max(dist / reach, 0.0001), 1.55) * 1.50);\n"
"    vec3 col = max(glow, vec3(0.0)) * uBrightness * fade;\n"
"    float noise = fract(sin(dot(vUV * uScreenSize, vec2(12.9898, 78.233))) * 43758.5453) - 0.5;\n"
"    col = clamp(col + noise / 255.0, 0.0, 1.0);\n"
"    fragColor = vec4(col, 1.0);\n"
"}\n";

typedef struct {
    GLuint fbo;
    GLuint tex;
    int w;
    int h;
} GLTarget;

@implementation MovieView {
    mpv_handle *player;
    mpv_render_context *renderer;

    BOOL ambientEnabled;
    float ambientBrightness;
    float ambientSpread;

    BOOL glReady;
    GLuint vao;
    GLuint progExtract;
    GLuint progBlur;
    GLuint progCompose;

    GLTarget videoTarget;
    GLTarget blurA1, blurA2; // 192x108 near blur
    GLTarget blurB1, blurB2; // 64x36 far blur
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
    ambientBrightness = 0.75f;
    ambientSpread = 0.95f;
    return self;
}

- (void)setAmbientEnabled:(BOOL)enabled brightness:(double)brightness spread:(double)spread {
    ambientEnabled = enabled;
    ambientBrightness = (float)fmax(0.0, fmin(2.0, brightness));
    ambientSpread = (float)fmax(0.15, fmin(2.0, spread));
    dispatch_async(dispatch_get_main_queue(), ^{
        self.needsDisplay = YES;
    });
}

- (GLuint)compileShader:(GLenum)type source:(const char *)src {
    GLuint s = glCreateShader(type);
    glShaderSource(s, 1, &src, NULL);
    glCompileShader(s);
    GLint ok = 0;
    glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[512];
        glGetShaderInfoLog(s, sizeof(log), NULL, log);
        NSLog(@"MovieView shader error: %s", log);
        glDeleteShader(s);
        return 0;
    }
    return s;
}

- (GLuint)linkProgramWithFrag:(const char *)fragSrc {
    GLuint vs = [self compileShader:GL_VERTEX_SHADER source:kQuadVert];
    GLuint fs = [self compileShader:GL_FRAGMENT_SHADER source:fragSrc];
    if (!vs || !fs) {
        if (vs) glDeleteShader(vs);
        if (fs) glDeleteShader(fs);
        return 0;
    }
    GLuint p = glCreateProgram();
    glAttachShader(p, vs);
    glAttachShader(p, fs);
    glLinkProgram(p);
    glDeleteShader(vs);
    glDeleteShader(fs);
    GLint ok = 0;
    glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (!ok) {
        char log[512];
        glGetProgramInfoLog(p, sizeof(log), NULL, log);
        NSLog(@"MovieView link error: %s", log);
        glDeleteProgram(p);
        return 0;
    }
    return p;
}

- (void)destroyTarget:(GLTarget *)t {
    if (t->tex) { glDeleteTextures(1, &t->tex); t->tex = 0; }
    if (t->fbo) { glDeleteFramebuffers(1, &t->fbo); t->fbo = 0; }
    t->w = 0;
    t->h = 0;
}

- (BOOL)ensureTarget:(GLTarget *)t width:(int)w height:(int)h {
    if (w <= 0 || h <= 0) return NO;
    if (t->fbo && t->tex && t->w == w && t->h == h) return YES;
    [self destroyTarget:t];
    glGenTextures(1, &t->tex);
    glBindTexture(GL_TEXTURE_2D, t->tex);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA16F, w, h, 0, GL_RGBA, GL_HALF_FLOAT, NULL);

    glGenFramebuffers(1, &t->fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, t->fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, t->tex, 0);
    GLenum status = glCheckFramebufferStatus(GL_FRAMEBUFFER);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glBindTexture(GL_TEXTURE_2D, 0);
    if (status != GL_FRAMEBUFFER_COMPLETE) {
        [self destroyTarget:t];
        return NO;
    }
    t->w = w;
    t->h = h;
    return YES;
}

- (BOOL)setupAmbientPipeline {
    if (glReady) return YES;
    glGenVertexArrays(1, &vao);
    progExtract = [self linkProgramWithFrag:kExtractFrag];
    progBlur = [self linkProgramWithFrag:kBlurFrag];
    progCompose = [self linkProgramWithFrag:kComposeFrag];
    if (!progExtract || !progBlur || !progCompose) return NO;
    if (![self ensureTarget:&blurA1 width:192 height:108] ||
        ![self ensureTarget:&blurA2 width:192 height:108] ||
        ![self ensureTarget:&blurB1 width:64 height:36] ||
        ![self ensureTarget:&blurB2 width:64 height:36]) {
        return NO;
    }
    glReady = YES;
    return YES;
}

- (void)cleanupAmbientPipeline {
    [self destroyTarget:&videoTarget];
    [self destroyTarget:&blurA1];
    [self destroyTarget:&blurA2];
    [self destroyTarget:&blurB1];
    [self destroyTarget:&blurB2];
    if (progExtract) { glDeleteProgram(progExtract); progExtract = 0; }
    if (progBlur) { glDeleteProgram(progBlur); progBlur = 0; }
    if (progCompose) { glDeleteProgram(progCompose); progCompose = 0; }
    if (vao) { glDeleteVertexArrays(1, &vao); vao = 0; }
    glReady = NO;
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
                NSString *device = [name stringByReplacingCharactersInRange:NSMakeRange(0, 9) withString:@"coreaudio_exclusive"];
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

- (void)runBlurFrom:(GLTarget *)src through:(GLTarget *)tmp to:(GLTarget *)dst passes:(int)passes {
    glUseProgram(progBlur);
    glUniform1i(glGetUniformLocation(progBlur, "uTex"), 0);
    GLint stepLoc = glGetUniformLocation(progBlur, "uStep");
    glActiveTexture(GL_TEXTURE0);
    for (int i = 0; i < passes; ++i) {
        GLTarget *input = (i == 0) ? src : dst;
        // Horizontal pass -> tmp
        glBindFramebuffer(GL_FRAMEBUFFER, tmp->fbo);
        glViewport(0, 0, tmp->w, tmp->h);
        glBindTexture(GL_TEXTURE_2D, input->tex);
        glUniform2f(stepLoc, 1.0f / (float)tmp->w, 0.0f);
        glDrawArrays(GL_TRIANGLES, 0, 3);
        // Vertical pass -> dst
        glBindFramebuffer(GL_FRAMEBUFFER, dst->fbo);
        glViewport(0, 0, dst->w, dst->h);
        glBindTexture(GL_TEXTURE_2D, tmp->tex);
        glUniform2f(stepLoc, 0.0f, 1.0f / (float)dst->h);
        glDrawArrays(GL_TRIANGLES, 0, 3);
    }
}

- (void)drawRect:(NSRect)rect {
    if (!renderer) return;
    [self.openGLContext makeCurrentContext];
    NSSize size = [self convertSizeToBacking:self.bounds.size];
    int width = (int)size.width;
    int height = (int)size.height;
    if (width <= 0 || height <= 0) {
        [NSOpenGLContext clearCurrentContext];
        return;
    }

    GLint screenFBO = 0;
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &screenFBO);

    double va = [self videoAspect];
    double wa = (double)width / (double)height;
    float padX = 0.0f, padY = 0.0f;
    if (va > 0.2) {
        if (va > wa * 1.004) padY = (float)fmin(0.45, fmax(0.0, (1.0 - (wa / va)) * 0.5));
        else if (wa > va * 1.004) padX = (float)fmin(0.45, fmax(0.0, (1.0 - (va / wa)) * 0.5));
    }

    BOOL useAmbient = ambientEnabled && (padX > 0.002f || padY > 0.002f) &&
                      [self setupAmbientPipeline] &&
                      [self ensureTarget:&videoTarget width:width height:height];

    int flip = 1;
    mpv_render_context_update(renderer);

    if (!useAmbient) {
        mpv_opengl_fbo target = {.fbo = screenFBO, .w = width, .h = height};
        mpv_render_param params[] = {
            {MPV_RENDER_PARAM_OPENGL_FBO, &target},
            {MPV_RENDER_PARAM_FLIP_Y, &flip}, {0}
        };
        mpv_render_context_render(renderer, params);
        [self.openGLContext flushBuffer];
        return;
    }

    // 1. Render crisp aspect-preserving mpv frame into offscreen FBO.
    mpv_opengl_fbo offscreen = {.fbo = (int)videoTarget.fbo, .w = width, .h = height};
    mpv_render_param params[] = {
        {MPV_RENDER_PARAM_OPENGL_FBO, &offscreen},
        {MPV_RENDER_PARAM_FLIP_Y, &flip}, {0}
    };
    mpv_render_context_render(renderer, params);

    // 2. Multi-pass Gaussian blur pyramid for smooth cinema glow.
    glDisable(GL_DEPTH_TEST);
    glDisable(GL_BLEND);
    glDisable(GL_SCISSOR_TEST);
    glBindVertexArray(vao);

    float rectX = padX, rectY = padY, rectW = 1.0f - 2.0f * padX, rectH = 1.0f - 2.0f * padY;

    // Extract active picture into blurA1 (192x108)
    glBindFramebuffer(GL_FRAMEBUFFER, blurA1.fbo);
    glViewport(0, 0, blurA1.w, blurA1.h);
    glUseProgram(progExtract);
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, videoTarget.tex);
    glUniform1i(glGetUniformLocation(progExtract, "uTex"), 0);
    glUniform4f(glGetUniformLocation(progExtract, "uRect"), rectX, rectY, rectW, rectH);
    glDrawArrays(GL_TRIANGLES, 0, 3);

    // Near blur (2 separable Gaussian passes at 192x108) -> blurA1
    [self runBlurFrom:&blurA1 through:&blurA2 to:&blurA1 passes:2];

    // Downsample to 64x36 and run 3 wide Gaussian passes -> blurB1
    [self runBlurFrom:&blurA1 through:&blurB2 to:&blurB1 passes:3];

    // 3. Final composite to display framebuffer.
    glBindFramebuffer(GL_FRAMEBUFFER, screenFBO);
    glViewport(0, 0, width, height);
    glUseProgram(progCompose);
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, videoTarget.tex);
    glUniform1i(glGetUniformLocation(progCompose, "uVideo"), 0);
    glActiveTexture(GL_TEXTURE1);
    glBindTexture(GL_TEXTURE_2D, blurA1.tex);
    glUniform1i(glGetUniformLocation(progCompose, "uBlurNear"), 1);
    glActiveTexture(GL_TEXTURE2);
    glBindTexture(GL_TEXTURE_2D, blurB1.tex);
    glUniform1i(glGetUniformLocation(progCompose, "uBlurFar"), 2);
    glUniform4f(glGetUniformLocation(progCompose, "uRect"), rectX, rectY, rectW, rectH);
    glUniform1f(glGetUniformLocation(progCompose, "uBrightness"), ambientBrightness);
    glUniform1f(glGetUniformLocation(progCompose, "uSpread"), ambientSpread);
    glUniform2f(glGetUniformLocation(progCompose, "uScreenSize"), (float)width, (float)height);
    glDrawArrays(GL_TRIANGLES, 0, 3);

    glBindVertexArray(0);
    glUseProgram(0);
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, 0);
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
    if (renderer) {
        mpv_render_context_set_update_callback(renderer, NULL, NULL);
        [self.openGLContext makeCurrentContext];
        [self cleanupAmbientPipeline];
        mpv_render_context_free(renderer);
        renderer = NULL;
        [NSOpenGLContext clearCurrentContext];
    }
    if (player) {
        mpv_handle *old = player;
        player = NULL;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            mpv_terminate_destroy(old);
        });
    }
}
@end