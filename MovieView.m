#import "MovieView.h"
#import <OpenGL/gl3.h>
#import <mpv/client.h>
#import <mpv/render_gl.h>
#import <dlfcn.h>

static void *lookup(void *ctx, const char *name) {
    return dlsym(RTLD_DEFAULT, name);
}

static void redraw(void *ctx) {
    MovieView *view = (__bridge MovieView *)ctx;
    dispatch_async(dispatch_get_main_queue(), ^{
        view.needsDisplay = YES;
    });
}

@implementation MovieView {
    mpv_handle *player;
    mpv_render_context *renderer;
}

- (instancetype)init {
    NSOpenGLPixelFormatAttribute attributes[] = {
        NSOpenGLPFAOpenGLProfile, NSOpenGLProfileVersion3_2Core,
        NSOpenGLPFAAccelerated, NSOpenGLPFADoubleBuffer, 0
    };
    NSOpenGLPixelFormat *format = [[NSOpenGLPixelFormat alloc] initWithAttributes:attributes];
    self = [super initWithFrame:NSMakeRect(0,0,960,540) pixelFormat:format];
    self.wantsBestResolutionOpenGLSurface = YES;
    self.wantsLayer = YES;
    return self;
}

- (BOOL)start:(NSString *)path options:(NSDictionary<NSString *,NSString *> *)options {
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
                NSString *device = [name stringByReplacingCharactersInRange:NSMakeRange(0,9) withString:@"coreaudio_exclusive"];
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
    [self send:@[@"loadfile",path]];
    return YES;
}

- (void)drawRect:(NSRect)rect {
    if (!renderer) return;
    [self.openGLContext makeCurrentContext];
    NSSize size = [self convertSizeToBacking:self.bounds.size];
    GLint buffer = 0;
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &buffer);
    mpv_opengl_fbo target = {.fbo = buffer, .w = size.width, .h = size.height};
    int flip = 1;
    mpv_render_param params[] = {
        {MPV_RENDER_PARAM_OPENGL_FBO, &target},
        {MPV_RENDER_PARAM_FLIP_Y, &flip}, {0}
    };
    mpv_render_context_update(renderer);
    mpv_render_context_render(renderer, params);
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
