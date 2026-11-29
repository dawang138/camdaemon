#import "Config.h"
#import <AVFoundation/AVFoundation.h>

static NSUserDefaults *suiteDefaults(void) {
    static NSUserDefaults *ud;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ ud = [[NSUserDefaults alloc] initWithSuiteName:@"com.local.camdaemon"]; });
    return ud;
}

static int envInt(NSString *key, int fallback) {
    NSString *v = NSProcessInfo.processInfo.environment[key];
    if (v.length == 0) return fallback;
    return v.intValue;
}

static CGFloat envFloat(NSString *key, CGFloat fallback) {
    NSString *v = NSProcessInfo.processInfo.environment[key];
    if (v.length == 0) return fallback;
    return v.doubleValue;
}

static NSString *envStr(NSString *key, NSString *fallback) {
    NSString *v = NSProcessInfo.processInfo.environment[key];
    return v.length ? v : fallback;
}

static BOOL envBool(NSString *key, BOOL fallback) {
    NSString *v = NSProcessInfo.processInfo.environment[key];
    if (v.length == 0) return fallback;
    return [v isEqualToString:@"1"] || [v.lowercaseString isEqualToString:@"true"];
}

@implementation Config

+ (instancetype)defaultConfig {
    Config *c = [[Config alloc] init];
    return c;
}

- (NSString *)listenHost { return envStr(@"CAM_HOST", @"0.0.0.0"); }
- (int)listenPort { return envInt(@"CAM_PORT", 8090); }
- (NSString *)sessionPreset { return envStr(@"CAM_PRESET", @"AVCaptureSessionPreset1280x720"); }
- (CGFloat)streamJpegQuality { return envFloat(@"CAM_STREAM_Q", 0.55); }
- (CGFloat)snapshotJpegQuality { return envFloat(@"CAM_SNAP_Q", 0.92); }
- (int)streamMaxWidth { return envInt(@"CAM_STREAM_W", 640); }
- (int)snapshotMaxWidth { return envInt(@"CAM_SNAP_W", 1920); }
- (BOOL)verboseLog { return envBool(@"CAM_VERBOSE", YES); }
- (BOOL)audioOn {
    NSUserDefaults *ud = suiteDefaults();
    if ([ud objectForKey:@"audioOn"] != nil) return [ud boolForKey:@"audioOn"];
    return envBool(@"CAM_AUDIO_ON", YES);
}
- (NSTimeInterval)staleThreshold { return envFloat(@"CAM_STALE_SECS", 8.0); }
- (int)audioSampleRate { return envInt(@"CAM_AUDIO_RATE", 16000); }
- (NSString *)quality {
    NSUserDefaults *ud = suiteDefaults();
    NSString *q = [ud stringForKey:@"quality"];
    if (q.length) return q;
    return envStr(@"CAM_QUALITY", @"720");
}
- (CGFloat)zoomFactor {
    NSUserDefaults *ud = suiteDefaults();
    if ([ud objectForKey:@"zoomFactor"] != nil) return [ud doubleForKey:@"zoomFactor"];
    return envFloat(@"CAM_ZOOM", 1.0);
}

- (int)rtspPort { return envInt(@"CAM_RTSP_PORT", 8554); }
- (NSString *)rtspPath { return envStr(@"CAM_RTSP_PATH", @"/cam"); }
- (int)videoFps {
    NSUserDefaults *ud = suiteDefaults();
    if ([ud objectForKey:@"videoFps"] != nil) return (int)[ud integerForKey:@"videoFps"];
    return envInt(@"CAM_VIDEO_FPS", 30);
}
- (int)videoBitrate { return envInt(@"CAM_VIDEO_BITRATE", 2500000); }
- (NSString *)videoProfile { return envStr(@"CAM_VIDEO_PROFILE", @"baseline"); }
- (int)gop { return envInt(@"CAM_GOP", 40); }
- (int)aacSampleRate { return envInt(@"CAM_AAC_RATE", 44100); }
- (int)aacBitrate { return envInt(@"CAM_AAC_BITRATE", 32000); }

+ (NSString *)presetForQuality:(NSString *)quality {
    if ([quality isEqualToString:@"480"])   return AVCaptureSessionPreset640x480;
    if ([quality isEqualToString:@"1080"]) return AVCaptureSessionPreset1920x1080;
    if ([quality isEqualToString:@"photo"]) return AVCaptureSessionPresetPhoto;
    return AVCaptureSessionPreset1280x720;
}

+ (void)setAudioOn:(BOOL)on {
    [suiteDefaults() setBool:on forKey:@"audioOn"];
}
+ (void)setQuality:(NSString *)quality {
    if (quality.length) [suiteDefaults() setObject:quality forKey:@"quality"];
}
+ (void)setZoomFactor:(CGFloat)zoom {
    [suiteDefaults() setDouble:zoom forKey:@"zoomFactor"];
}

+ (void)setVideoFps:(int)fps {
    if (fps <= 0) return;
    [suiteDefaults() setInteger:fps forKey:@"videoFps"];
}

@end
