//
//  wxsteps.m —— 微信步数注入 dylib（v3 精准版）
//
//  目标进程：微信（com.tencent.xin）
//
//  依据 v2 诊断弹窗实测：微信不走 CMPedometer，
//  走的是 HealthKit 的 HKStatisticsQuery —— 直接对「步数」样本做统计查询。
//
//  v3 手法：
//    1. Hook -[HKStatisticsQuery initWithSampleType:predicate:options:completionHandler:]
//    2. 包装 completionHandler，在系统返回真实 HKStatistics 后，
//       把它的 sumQuantity 改写为我们的目标值，再交给微信
//    3. 若真实 result 为 nil（当日无样本），则自行构造一个 HKStatistics
//    4. 只对「步数」类型生效，其他健康指标原样透传
//    5. 保留诊断弹窗，报告命中次数与改写结果
//
//  健康 App 里的真实数据不动，微信读到的永远是目标值。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <dispatch/dispatch.h>
#import <string.h>

#define WX_DEFAULT_STEPS 20005

#pragma mark - 全局

static NSInteger gSteps = WX_DEFAULT_STEPS;
static void (^gUpdateHandler)(id, NSError *) = nil;
static NSDate *gUpdateStart = nil;
static dispatch_source_t gTimer = nil;

static int gStepQueryCount = 0;      // 命中步数统计查询的次数
static int gPatchOK = 0;             // 成功改写系统对象的次数
static int gPatchNil = 0;            // 自行构造对象的次数

// 原实现
static IMP o_query = NULL;
static IMP o_start = NULL;
static IMP o_stop  = NULL;
static IMP o_executeQuery = NULL;
static IMP o_statsInit = NULL;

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

static void WXP_alertOnce(NSString *key, NSString *title, NSString *msg) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gShownKeys = [NSMutableSet new]; });
    @synchronized (gShownKeys) {
        if ([gShownKeys containsObject:key]) { return; }
        [gShownKeys addObject:key];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        WXP_alertNow(title, msg);
    });
}

#pragma mark - 取值

static NSInteger wx_currentSteps(void) {
    static time_t lastCheck = 0;
    static NSInteger cached = 0;
    time_t now = time(NULL);
    if (lastCheck != 0 && now - lastCheck < 5 && cached > 0) { return cached; }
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

#pragma mark - 类型判断

static BOOL wx_isStepType(id sampleType) {
    if (!sampleType) { return NO; }
    NSString *ident = nil;
    @try { ident = [sampleType valueForKey:@"identifier"]; } @catch (NSException *e) { ident = nil; }
    if (!ident) {
        @try { ident = [sampleType description]; } @catch (NSException *e) { ident = nil; }
    }
    if (![ident isKindOfClass:[NSString class]]) { return NO; }
    return [ident containsString:@"StepCount"];
}

#pragma mark - 伪造 / 改写 HKStatistics

static id wx_makeQuantity(double steps) {
    Class qCls = NSClassFromString(@"HKQuantity");
    Class uCls = NSClassFromString(@"HKUnit");
    if (!qCls || !uCls) { return nil; }

    id unit = nil;
    @try {
        unit = ((id (*)(id, SEL))objc_msgSend)(uCls, NSSelectorFromString(@"countUnit"));
    } @catch (NSException *e) { unit = nil; }
    if (!unit) { return nil; }

    id qty = nil;
    @try {
        qty = ((id (*)(id, SEL, id, double))objc_msgSend)(
                  qCls, NSSelectorFromString(@"quantityWithUnit:doubleValue:"), unit, steps);
    } @catch (NSException *e) { qty = nil; }
    return qty;
}

// 把已存在的 HKStatistics 的 sumQuantity 改掉
static BOOL wx_patchStatistics(id st, double steps) {
    if (!st) { return NO; }
    id qty = wx_makeQuantity(steps);
    if (!qty) { return NO; }

    Class cls = object_getClass(st);
    BOOL patched = NO;
    unsigned int n = 0;
    Ivar *ivars = class_copyIvarList(cls, &n);
    for (unsigned int i = 0; i < n; i++) {
        const char *nm = ivar_getName(ivars[i]);
        if (!nm) { continue; }
        if (strstr(nm, "umQuantity") || strcmp(nm, "_sum") == 0 || strcmp(nm, "sum") == 0) {
            object_setIvar(st, ivars[i], qty);
            patched = YES;
        }
    }
    free(ivars);

    if (!patched) {
        @try {
            [st setValue:qty forKey:@"sumQuantity"];
            patched = YES;
        } @catch (NSException *e) { }
    }
    return patched;
}

// 从零构造 HKStatistics（真实 result 为 nil 时用）
static id wx_buildStatistics(id sampleType, double steps) {
    Class cls = NSClassFromString(@"HKStatistics");
    if (!cls) { return nil; }
    id st = nil;
    @try { st = [cls alloc]; } @catch (NSException *e) { return nil; }
    if (!st) { return nil; }

    if (!wx_patchStatistics(st, steps)) { return nil; }

    unsigned int n = 0;
    Ivar *ivars = class_copyIvarList(cls, &n);
    for (unsigned int i = 0; i < n; i++) {
        const char *nm = ivar_getName(ivars[i]);
        if (nm && (strstr(nm, "quantityType") || strstr(nm, "sampleType"))) {
            @try { object_setIvar(st, ivars[i], sampleType); } @catch (NSException *e) { }
        }
    }
    free(ivars);

    return st;
}

#pragma mark - CMPedometer Hook（保留，个别版本仍可能走它）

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
    } @catch (NSException *e) { }
    return d;
}

static void wx_query(id self, SEL _cmd, NSDate *from, NSDate *to,
                     void (^handler)(id, NSError *)) {
    id d = wx_makeData(from, to);
    if (!d) {
        if (o_query) {
            ((void (*)(id, SEL, NSDate *, NSDate *, void (^)(id, NSError *)))o_query)
                (self, _cmd, from, to, handler);
        }
        return;
    }
    if (handler) {
        dispatch_async(dispatch_get_main_queue(), ^{ handler(d, nil); });
    }
}

static void wx_start(id self, SEL _cmd, NSDate *from,
                     void (^handler)(id, NSError *)) {
    gUpdateHandler = [handler copy];
    gUpdateStart = (from ? from : [NSDate date]);
    if (!handler) { return; }
    NSDate *start = gUpdateStart;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gUpdateHandler) { gUpdateHandler(wx_makeData(start, [NSDate date]), nil); }
    });

    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                        dispatch_get_main_queue());
        dispatch_source_set_timer(gTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, 5ull * NSEC_PER_SEC),
                                  5ull * NSEC_PER_SEC, NSEC_PER_SEC);
        dispatch_source_set_event_handler(gTimer, ^{
            if (gUpdateHandler) { gUpdateHandler(wx_makeData(gUpdateStart, [NSDate date]), nil); }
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

#pragma mark - HealthKit 主攻：HKStatisticsQuery

typedef id (*StatsInitFn)(id, SEL, id, id, NSUInteger, void (^)(id, id, NSError *));

static id wx_statsInit(id self, SEL _cmd, id sampleType, id predicate,
                       NSUInteger options, void (^handler)(id, id, NSError *)) {
    BOOL isStep = wx_isStepType(sampleType);

    void (^wrapped)(id, id, NSError *) = ^(id q, id result, NSError *err) {
        if (!isStep) {
            if (handler) { handler(q, result, err); }
            return;
        }

        int idx = __sync_add_and_fetch(&gStepQueryCount, 1);
        NSInteger target = wx_currentSteps();

        id out = nil;
        if (result) {
            if (wx_patchStatistics(result, (double)target)) {
                __sync_add_and_fetch(&gPatchOK, 1);
                out = result;
            }
        }
        if (!out) {
            out = wx_buildStatistics(sampleType, (double)target);
            if (out) { __sync_add_and_fetch(&gPatchNil, 1); }
        }

        if (idx <= 2) {
            WXP_alertOnce([NSString stringWithFormat:@"sq_%d", idx],
                          @"已接管步数统计",
                          [NSString stringWithFormat:
                           @"第 %d 次步数统计查询\n系统原结果：%@\n改写为：%ld\n返回：%@",
                           idx,
                           (result ? @"有" : @"无（自行构造）"),
                           (long)target,
                           (out ? @"已替换" : @"失败，退回原值")]);
        }

        if (out) {
            if (handler) { handler(q, out, nil); }
        } else {
            if (handler) { handler(q, result, err); }
        }
    };

    if (o_statsInit) {
        return ((StatsInitFn)o_statsInit)(self, _cmd, sampleType, predicate, options, wrapped);
    }
    return nil;
}

static void wx_executeQuery(id self, SEL _cmd, id query) {
    NSString *cls = NSStringFromClass([query class]);
    if (![cls containsString:@"StatisticsQuery"]) {
        WXP_alertOnce([@"hk_q_" stringByAppendingString:cls],
                      @"HealthKit 查询",
                      [NSString stringWithFormat:@"微信发起了 %@", cls]);
    }
    if (o_executeQuery) {
        ((void (*)(id, SEL, id))o_executeQuery)(self, _cmd, query);
    }
}

#pragma mark - 安装

static void wx_install(void) {
    static BOOL doneCM = NO;
    static BOOL doneHK = NO;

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
            m = class_getClassMethod(cls, @selector(authorizationStatus));
            if (m) { method_setImplementation(m, (IMP)wx_authorized); }
        }
    }

    if (!doneHK) {
        dlopen("/System/Library/Frameworks/HealthKit.framework/HealthKit", RTLD_NOW);
        Class hk = NSClassFromString(@"HKHealthStore");
        Class sq = NSClassFromString(@"HKStatisticsQuery");
        BOOL ok = YES;

        if (hk) {
            Method m = class_getInstanceMethod(hk, @selector(executeQuery:));
            if (m) { o_executeQuery = method_setImplementation(m, (IMP)wx_executeQuery); }
        }

        if (sq) {
            SEL sel = NSSelectorFromString(@"initWithSampleType:predicate:options:completionHandler:");
            Method m = class_getInstanceMethod(sq, sel);
            if (m) {
                o_statsInit = method_setImplementation(m, (IMP)wx_statsInit);
                NSLog(@"[wxsteps] HKStatisticsQuery 已接管");
            } else {
                NSLog(@"[wxsteps] 未找到 HKStatisticsQuery init");
                ok = NO;
            }
        } else {
            ok = NO;
        }

        if (ok) { doneHK = YES; }
    }
}

__attribute__((constructor))
static void wxsteps_ctor(void) {
    NSLog(@"[wxsteps] v3 dylib loaded, steps=%ld", (long)wx_currentSteps());

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        WXP_alertOnce(@"boot", @"wxsteps v3 已加载",
                      [NSString stringWithFormat:
                       @"目标步数 %ld\n\n现在打开「微信运动」页面并下拉刷新。\n若出现「已接管步数统计」，说明改写成功。",
                       (long)wx_currentSteps()]);
    });

    for (int i = 0; i < 20; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ wx_install(); });
    }
}
