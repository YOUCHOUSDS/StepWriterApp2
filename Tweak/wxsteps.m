//
//  wxsteps.m —— 微信步数注入 dylib（v2 诊断 + 双路径 Hook）
//
//  目标进程：微信（com.tencent.xin）
//
//  v2 相比 v1 的变化：
//    1. 加载即弹窗自证，确认 dylib 真的被 dyld 装载（排除“注入成功但未加载”）
//    2. CoreMotion 调用命中时弹窗，确认微信是否走 CMPedometer
//    3. 额外 Hook HealthKit 的 HKHealthStore executeQuery / 授权请求，
//       把微信发起的查询类名与样本类型弹出来，定位它到底从哪儿取步数
//    4. 所有诊断弹窗一次性，不刷屏
//
//  编译：见 codemagic.yaml 的 wxsteps-dylib workflow
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <dispatch/dispatch.h>

#define WX_DEFAULT_STEPS 20005

#pragma mark - 全局

static NSInteger gSteps = WX_DEFAULT_STEPS;
static void (^gUpdateHandler)(id, NSError *) = nil;
static NSDate *gUpdateStart = nil;
static dispatch_source_t gTimer = nil;

// 原实现
static IMP o_query = NULL;
static IMP o_start = NULL;
static IMP o_stop  = NULL;
static IMP o_executeQuery = NULL;
static IMP o_requestAuth = NULL;

#pragma mark - 弹窗（诊断用）

static NSMutableSet *gShownKeys = nil;

static void WXP_alertNow(NSString *title, NSString *msg) {
    UIApplication *app = [UIApplication sharedApplication];
    UIWindow *key = nil;
    for (UIWindow *w in app.windows) {
        if (w.isKeyWindow) { key = w; break; }
    }
    if (!key) { key = app.windows.firstObject; }
    UIViewController *root = key.rootViewController;
    if (!root) { return; }
    int guard = 0;
    while (root.presentedViewController && guard++ < 8) {
        root = root.presentedViewController;
    }
    UIAlertController *a =
        [UIAlertController alertControllerWithTitle:title
                                            message:msg
                                     preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"关闭"
                                         style:UIAlertActionStyleCancel
                                       handler:nil]];
    [root presentViewController:a animated:YES completion:nil];
}

// 同 key 只弹一次；延迟 1 秒等微信的窗口就绪
static void WXP_alertOnce(NSString *key, NSString *title, NSString *msg) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gShownKeys = [NSMutableSet new];
    });
    @synchronized (gShownKeys) {
        if ([gShownKeys containsObject:key]) { return; }
        [gShownKeys addObject:key];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        WXP_alertNow(title, msg);
    });
}

#pragma mark - 取值

static NSInteger wx_currentSteps(void) {
    static time_t lastCheck = 0;
    static NSInteger cached = 0;
    time_t now = time(NULL);
    if (lastCheck != 0 && now - lastCheck < 5 && cached > 0) {
        return cached;
    }
    lastCheck = now;
    cached = gSteps;

    NSString *path = @"/var/mobile/Library/Preferences/wxsteps.txt";
    NSString *s = [NSString stringWithContentsOfFile:path
                                            encoding:NSUTF8StringEncoding
                                               error:NULL];
    if (s.length) {
        NSInteger v = s.integerValue;
        if (v > 0 && v < 200000) { cached = v; }
    }
    return cached;
}

#pragma mark - 伪造 CMPedometerData

static id wx_makeData(NSDate *start, NSDate *end) {
    Class cls = NSClassFromString(@"CMPedometerData");
    if (!cls) { return nil; }
    id d = [[cls alloc] init];
    NSInteger n = wx_currentSteps();
    @try {
        [d setValue:@(n)          forKey:@"numberOfSteps"];
        [d setValue:@(n * 0.72)   forKey:@"distance"];
        [d setValue:@(n / 1200.0) forKey:@"floorsAscended"];
        [d setValue:@(0)          forKey:@"floorsDescended"];
        [d setValue:(start ? start : [NSDate date]) forKey:@"startDate"];
        [d setValue:(end   ? end   : [NSDate date]) forKey:@"endDate"];
    } @catch (NSException *e) {
        NSLog(@"[wxsteps] KVC 失败：%@", e.reason);
    }
    return d;
}

#pragma mark - CMPedometer Hook

static void wx_query(id self, SEL _cmd, NSDate *from, NSDate *to,
                     void (^handler)(id, NSError *)) {
    WXP_alertOnce(@"cm_query", @"命中 CMPedometer",
                  @"微信调用了 queryPedometerData，步数已被接管");
    id d = wx_makeData(from, to);
    if (!d) {
        if (o_query) {
            ((void (*)(id, SEL, NSDate *, NSDate *, void (^)(id, NSError *)))o_query)
                (self, _cmd, from, to, handler);
        }
        return;
    }
    if (!handler) { return; }
    dispatch_async(dispatch_get_main_queue(), ^{
        handler(d, nil);
    });
}

static void wx_start(id self, SEL _cmd, NSDate *from,
                     void (^handler)(id, NSError *)) {
    WXP_alertOnce(@"cm_start", @"命中 CMPedometer",
                  @"微信调用了 startUpdates，步数已被接管");
    gUpdateHandler = [handler copy];
    gUpdateStart = (from ? from : [NSDate date]);
    if (!handler) { return; }
    NSDate *start = gUpdateStart;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gUpdateHandler) {
            gUpdateHandler(wx_makeData(start, [NSDate date]), nil);
        }
    });

    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                        dispatch_get_main_queue());
        dispatch_source_set_timer(gTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, 5ull * NSEC_PER_SEC),
                                  5ull * NSEC_PER_SEC,
                                  NSEC_PER_SEC);
        dispatch_source_set_event_handler(gTimer, ^{
            if (gUpdateHandler) {
                gUpdateHandler(wx_makeData(gUpdateStart, [NSDate date]), nil);
            }
        });
        dispatch_resume(gTimer);
    });
}

static void wx_stop(id self, SEL _cmd) {
    gUpdateHandler = nil;
    if (o_stop) { ((void (*)(id, SEL))o_stop)(self, _cmd); }
}

static BOOL wx_yes(id self, SEL _cmd) { return YES; }
static NSInteger wx_authorized(id self, SEL _cmd) { return 3; }

#pragma mark - HealthKit Hook（诊断）

// -[HKHealthStore executeQuery:] —— 记录微信发起的查询类
static void wx_executeQuery(id self, SEL _cmd, id query) {
    NSString *cls = NSStringFromClass([query class]);
    WXP_alertOnce([@"hk_q_" stringByAppendingString:cls],
                  @"HealthKit 查询",
                  [NSString stringWithFormat:@"微信发起了 %@\n\n说明：微信走的是健康数据，不是 CMPedometer。", cls]);
    if (o_executeQuery) {
        ((void (*)(id, SEL, id))o_executeQuery)(self, _cmd, query);
    }
}

// -[HKHealthStore requestAuthorizationToShareTypes:readTypes:completion:]
static void wx_requestAuth(id self, SEL _cmd, id share, id read, void (^done)(BOOL, NSError *)) {
    NSMutableString *brief = [NSMutableString string];
    @try {
        NSSet *set = read;
        for (id t in set) {
            NSString *ident = nil;
            @try { ident = [t valueForKey:@"identifier"]; } @catch (NSException *e) { ident = nil; }
            if (ident) { [brief appendFormat:@"%@ ", ident]; }
        }
    } @catch (NSException *e) { }
    if (brief.length) {
        WXP_alertOnce(@"hk_auth", @"HealthKit 授权请求",
                      [NSString stringWithFormat:@"微信请求读取：\n%@", brief]);
    }
    if (o_requestAuth) {
        ((void (*)(id, SEL, id, id, void (^)(BOOL, NSError *)))o_requestAuth)(self, _cmd, share, read, done);
    }
}

#pragma mark - 安装

static void wx_install(void) {
    static BOOL doneCM = NO;
    static BOOL doneHK = NO;

    // --- CoreMotion ---
    if (!doneCM) {
        dlopen("/System/Library/Frameworks/CoreMotion.framework/CoreMotion", RTLD_NOW);
        Class cls = NSClassFromString(@"CMPedometer");
        if (cls) {
            doneCM = YES;
            Method m = NULL;

            m = class_getInstanceMethod(cls, @selector(queryPedometerDataFromDate:toDate:withHandler:));
            if (m) { o_query = method_setImplementation(m, (IMP)wx_query); }

            m = class_getInstanceMethod(cls, @selector(startUpdatesFromDate:withHandler:));
            if (m) { o_start = method_setImplementation(m, (IMP)wx_start); }

            m = class_getInstanceMethod(cls, @selector(stopPedometerUpdates));
            if (m) { o_stop = method_setImplementation(m, (IMP)wx_stop); }

            m = class_getClassMethod(cls, @selector(isStepCountingAvailable));
            if (m) { method_setImplementation(m, (IMP)wx_yes); }

            m = class_getClassMethod(cls, @selector(isDistanceAvailable));
            if (m) { method_setImplementation(m, (IMP)wx_yes); }

            m = class_getClassMethod(cls, @selector(isFloorCountingAvailable));
            if (m) { method_setImplementation(m, (IMP)wx_yes); }

            m = class_getClassMethod(cls, @selector(authorizationStatus));
            if (m) { method_setImplementation(m, (IMP)wx_authorized); }

            NSLog(@"[wxsteps] CMPedometer 安装完成");
        }
    }

    // --- HealthKit ---
    if (!doneHK) {
        dlopen("/System/Library/Frameworks/HealthKit.framework/HealthKit", RTLD_NOW);
        Class hk = NSClassFromString(@"HKHealthStore");
        if (hk) {
            doneHK = YES;

            Method m = class_getInstanceMethod(hk, @selector(executeQuery:));
            if (m) { o_executeQuery = method_setImplementation(m, (IMP)wx_executeQuery); }

            SEL authSel = NSSelectorFromString(@"requestAuthorizationToShareTypes:readTypes:completion:");
            Method m2 = class_getInstanceMethod(hk, authSel);
            if (m2) { o_requestAuth = method_setImplementation(m2, (IMP)wx_requestAuth); }

            NSLog(@"[wxsteps] HealthKit 诊断 Hook 安装完成");
        }
    }
}

__attribute__((constructor))
static void wxsteps_ctor(void) {
    NSLog(@"[wxsteps] v2 dylib loaded, steps=%ld", (long)wx_currentSteps());

    // 自证弹窗：确认 dylib 真的被装载
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        WXP_alertOnce(@"boot", @"wxsteps v2 已加载",
                      [NSString stringWithFormat:@"dylib 装载成功，目标步数 %ld\n\n接下来请在微信里打开「微信运动」页面，如果本插件命中接口，会再弹一条提示。",
                       (long)wx_currentSteps()]);
    });

    for (int i = 0; i < 20; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            wx_install();
        });
    }
}
