#import "MediaStore.h"

@implementation VideoSample
@end

@implementation AudioSample
@end

@interface MediaStore () {
    dispatch_queue_t _queue;
    VideoSample *_latestVideo;
    AudioSample *_latestAudio;
    NSMutableDictionary<NSString *, id> *_videoObservers;
    NSMutableDictionary<NSString *, id> *_audioObservers;
    NSData *_sps;
    NSData *_pps;
}
@end

@implementation MediaStore

@synthesize sps = _sps;
@synthesize pps = _pps;

- (instancetype)init {
    self = [super init];
    if (self) {
        _queue = dispatch_queue_create("com.local.camdaemon.mediastore", DISPATCH_QUEUE_SERIAL);
        _videoObservers = [NSMutableDictionary dictionary];
        _audioObservers = [NSMutableDictionary dictionary];
    }
    return self;
}

- (void)setVideoSample:(VideoSample *)sample {
    __block NSDictionary *blocks;
    dispatch_sync(_queue, ^{
        _latestVideo = sample;
        blocks = [_videoObservers copy];
    });
    for (id h in blocks.allValues) {
        void (^handler)(VideoSample *) = (void (^)(VideoSample *))h;
        handler(sample);
    }
}

- (VideoSample *)latestVideo {
    __block VideoSample *s = nil;
    dispatch_sync(_queue, ^{ s = _latestVideo; });
    return s;
}

- (void)setAudioSample:(AudioSample *)sample {
    __block NSDictionary *blocks;
    dispatch_sync(_queue, ^{
        _latestAudio = sample;
        blocks = [_audioObservers copy];
    });
    for (id h in blocks.allValues) {
        void (^handler)(AudioSample *) = (void (^)(AudioSample *))h;
        handler(sample);
    }
}

- (AudioSample *)latestAudio {
    __block AudioSample *s = nil;
    dispatch_sync(_queue, ^{ s = _latestAudio; });
    return s;
}

- (id)addVideoObserver:(void (^)(VideoSample *))handler {
    NSString *token = [NSUUID UUID].UUIDString;
    dispatch_sync(_queue, ^{ _videoObservers[token] = [handler copy]; });
    return token;
}

- (id)addAudioObserver:(void (^)(AudioSample *))handler {
    NSString *token = [NSUUID UUID].UUIDString;
    dispatch_sync(_queue, ^{ _audioObservers[token] = [handler copy]; });
    return token;
}

- (void)removeObserver:(id)token {
    NSString *t = token;
    if (!t) return;
    dispatch_sync(_queue, ^{
        [_videoObservers removeObjectForKey:t];
        [_audioObservers removeObjectForKey:t];
    });
}

- (void)requestKeyFrame {
    if (self.onRequestKeyFrame) self.onRequestKeyFrame();
}

- (void)resetParameters {
    dispatch_sync(_queue, ^{
        _sps = nil;
        _pps = nil;
        _latestVideo = nil;
    });
}

@end
