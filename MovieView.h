#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@interface MovieView : NSOpenGLView
- (instancetype)init;
- (BOOL)start:(NSString *)path options:(NSDictionary<NSString *, NSString *> *)options;
- (void)setAmbientEnabled:(BOOL)enabled brightness:(double)brightness spread:(double)spread;
- (void)send:(NSArray<NSString *> *)arguments;
- (NSString *)read:(NSString *)key;
- (NSString *)poll;
- (void)shutdown;
@end

NS_ASSUME_NONNULL_END