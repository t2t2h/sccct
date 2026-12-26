#import "SH.h"
#import <objc/runtime.h>
#import <AVFoundation/AVFoundation.h>

#define FAST_IO 0.005   // 5ms
#define MS0_IO  0.001   // أقل طلب، والنظام يرفعه لأقل قيمة يسمح بها الجهاز

static __weak id gEngine;          // محرك Agora الخاص بالتطبيق
static BOOL  gEnabled;
static BOOL  gMs0;
static float gVolume = 1.0f;       // 1.0 = الصوت الأصلي، 2.0 = ضعف

static BOOL (*origIO)(id, SEL, NSTimeInterval, NSError **);
static int  (*origRole)(id, SEL, NSInteger);
static int  (*origMuteLocal)(id, SEL, BOOL);
static int  (*origMuteRemote)(id, SEL, BOOL);
static int  (*origRoleOpt)(id, SEL, NSInteger, id);
static int  (*origJoinInfo)(id, SEL, id, id, id, NSUInteger, id);
static int  (*origJoin)(id, SEL, id, id, NSUInteger, id);
static int  (*origEnableAudio)(id, SEL);
static int  (*origProfile)(id, SEL, NSInteger, NSInteger);

static NSTimeInterval gAppIO;     // آخر قيمة طلبها التطبيق نفسه
static BOOL gForcedIO;            // هل غيّرنا المخزن؟

static void applyNow(void) {
    AVAudioSession *s = [AVAudioSession sharedInstance];
    // لا نلمس المخزن إلا إذا فعّلنا الميزة، وعند الإطفاء نرجع قيمة التطبيق
    if (origIO && (gEnabled || gForcedIO)) {
        NSTimeInterval target = gEnabled ? (gMs0 ? MS0_IO : FAST_IO) : (gAppIO > 0 ? gAppIO : 0.02);
        // إعادة طلب نفس القيمة تجبر المحرك يعيد التهيئة، وهذا يسبب تقطيع لحظي.
        // نطلب فقط إذا الفرق عن القيمة الحالية ملموس (أكثر من 1ms).
        if (fabs(s.IOBufferDuration - target) > 0.001) {
            origIO(s, @selector(setPreferredIOBufferDuration:error:), target, NULL);
        }
        gForcedIO = gEnabled;
    }
    SEL vol = NSSelectorFromString(@"adjustPlaybackSignalVolume:");
    id engine = gEngine;
    if ([engine respondsToSelector:vol]) {
        int (*send)(id, SEL, NSInteger) = (int (*)(id, SEL, NSInteger))[engine methodForSelector:vol];
        send(engine, vol, gEnabled ? (NSInteger)(gVolume * 100) : 100);
    }
}

static void capture(id engine) {
    BOOL isNew = (gEngine != engine);
    gEngine = engine;
    if (isNew && gEnabled) dispatch_async(dispatch_get_main_queue(), ^{ applyNow(); });
}

// نمنع التطبيق من تكبير مخزن الصوت لما تكون الميزة مفعّلة
static BOOL newIO(id self, SEL _cmd, NSTimeInterval d, NSError **err) {
    gAppIO = d;
    return origIO(self, _cmd, gEnabled ? MIN(d, gMs0 ? MS0_IO : FAST_IO) : d, err);
}
static int newRole(id self, SEL _cmd, NSInteger role) {
    capture(self);
    int r = origRole(self, _cmd, role);
    if (gEnabled) dispatch_async(dispatch_get_main_queue(), ^{ applyNow(); });
    return r;
}
static int newMuteLocal(id self, SEL _cmd, BOOL m)  { capture(self); return origMuteLocal(self, _cmd, m); }
static int newMuteRemote(id self, SEL _cmd, BOOL m) { capture(self); return origMuteRemote(self, _cmd, m); }

// نلتقط المحرك ونعيد تطبيق الإعدادات بعد دخول الغرفة (حتى للمستمع)
static void reapply(id engine) {
    capture(engine);
    if (gEnabled) dispatch_async(dispatch_get_main_queue(), ^{ applyNow(); });
}
static int newRoleOpt(id self, SEL _cmd, NSInteger role, id opt) {
    int r = origRoleOpt(self, _cmd, role, opt); reapply(self); return r;
}
static int newJoinInfo(id self, SEL _cmd, id token, id ch, id info, NSUInteger uid, id block) {
    int r = origJoinInfo(self, _cmd, token, ch, info, uid, block); reapply(self); return r;
}
static int newJoin(id self, SEL _cmd, id token, id ch, NSUInteger uid, id block) {
    int r = origJoin(self, _cmd, token, ch, uid, block); reapply(self); return r;
}
static int newEnableAudio(id self, SEL _cmd) {
    int r = origEnableAudio(self, _cmd); reapply(self); return r;
}
// AgoraAudioScenario: 0=default 1=chatroom 3=gameStreaming 5=chorus 6=meeting
// 3 (gameStreaming) هو الأقل معالجة وتأخيراً؛ 5 (chorus) الأعلى تأخيراً.
#define SH_LOW_LATENCY_SCENARIO 3

static int newProfile(id self, SEL _cmd, NSInteger profile, NSInteger scenario) {
    // التطبيق يطلب سيناريو معين (مثلاً غناء)؛ نفرض الأقل تأخيراً بدلاً عنه
    NSInteger forced = gEnabled ? SH_LOW_LATENCY_SCENARIO : scenario;
    int r = origProfile(self, _cmd, profile, forced);
    reapply(self);
    return r;
}

static void hook(Class cls, NSString *name, IMP newImp, void *orig) {
    Method m = class_getInstanceMethod(cls, NSSelectorFromString(name));
    if (!m || *(IMP *)orig) return;
    *(IMP *)orig = method_getImplementation(m);
    method_setImplementation(m, newImp);
}

// الوضع الإجباري: نعيد فرض الإعدادات كل ثانية وبعد تغيير السماعة أو المقاطعة
static void forceNow(void) {
    if (!gEnabled) return;
    AVAudioSession *s = [AVAudioSession sharedInstance];
    // نفس المبدأ: لا نعيد طلب التردد إلا إذا فعلاً تغير، لتفادي إعادة تهيئة المحرك
    if (fabs(s.preferredSampleRate - 48000.0) > 1.0) [s setPreferredSampleRate:48000 error:NULL];
    applyNow();
}

static NSTimer *gForceTimer;
static id gRouteObserver;
static id gInterruptObserver;

static void startForce(void) {
    if (gForceTimer) return;
    // كل 5 ثواني يكفي لاكتشاف ورجوع أي تغيير يسويه التطبيق، وتفادي تكرار التهيئة كل ثانية
    gForceTimer = [NSTimer scheduledTimerWithTimeInterval:5.0 repeats:YES block:^(NSTimer *t) { forceNow(); }];
    gRouteObserver = [[NSNotificationCenter defaultCenter] addObserverForName:AVAudioSessionRouteChangeNotification object:nil
        queue:[NSOperationQueue mainQueue]
        usingBlock:^(NSNotification *note) { forceNow(); }];
    gInterruptObserver = [[NSNotificationCenter defaultCenter] addObserverForName:AVAudioSessionInterruptionNotification object:nil
        queue:[NSOperationQueue mainQueue]
        usingBlock:^(NSNotification *note) { forceNow(); }];
    forceNow();
}

static void stopForce(void) {
    [gForceTimer invalidate];
    gForceTimer = nil;
    if (gRouteObserver) { [[NSNotificationCenter defaultCenter] removeObserver:gRouteObserver]; gRouteObserver = nil; }
    if (gInterruptObserver) { [[NSNotificationCenter defaultCenter] removeObserver:gInterruptObserver]; gInterruptObserver = nil; }
}

@implementation SHRoomBoost

+ (void)setForced:(BOOL)on { if (on) startForce(); else stopForce(); }

+ (void)install {
    hook([AVAudioSession class], @"setPreferredIOBufferDuration:error:", (IMP)newIO, &origIO);
    Class agora = NSClassFromString(@"AgoraRtcEngineKit");
    if (!agora) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                       dispatch_get_main_queue(), ^{ [SHRoomBoost install]; });
        return;
    }
    hook(agora, @"setClientRole:options:", (IMP)newRoleOpt, &origRoleOpt);
    hook(agora, @"joinChannelByToken:channelId:info:uid:joinSuccess:", (IMP)newJoinInfo, &origJoinInfo);
    hook(agora, @"joinChannelByToken:channelId:uid:joinSuccess:", (IMP)newJoin, &origJoin);
    hook(agora, @"enableAudio", (IMP)newEnableAudio, &origEnableAudio);
    hook(agora, @"setAudioProfile:scenario:", (IMP)newProfile, &origProfile);
    hook(agora, @"setClientRole:", (IMP)newRole, &origRole);
    hook(agora, @"muteLocalAudioStream:", (IMP)newMuteLocal, &origMuteLocal);
    hook(agora, @"muteAllRemoteAudioStreams:", (IMP)newMuteRemote, &origMuteRemote);
}

+ (void)setEnabled:(BOOL)on { gEnabled = on; applyNow(); }
+ (void)setMs0:(BOOL)on     { gMs0 = on; applyNow(); }
+ (void)setVolume:(float)v  { gVolume = v; if (gEnabled) applyNow(); }
+ (BOOL)engineFound { return gEngine != nil; }
+ (int)deviceLatencyMs {
    AVAudioSession *s = [AVAudioSession sharedInstance];
    return (int)((s.outputLatency + s.IOBufferDuration) * 1000);
}

@end
