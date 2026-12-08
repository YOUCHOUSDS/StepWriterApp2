//
//  wxsteps.m —— 微信步数注入 dylib（v4 取值点版）
//
//  目标进程：微信（com.tencent.xin）
//
//  演进：
//    v1/v2  Hook CMPedometer               → 微信不走它，无效
//    v2诊断 实测微信发 HKStatisticsQuery  → 定位成功
//    v3     改写 HKStatistics 的 ivar      → 不生效且闪退（_private 结构 + ARC 写 ivar）
//    v4     只 Hook -[HKStatistics sumQuantity] 的 getter → 只换返回值，不碰对象
//
//  v4 防崩要点：
//    1. 不 alloc 任何 HealthKit 私有对象，全部透传系统真实对象
//    2. 不动 ivar、不写内存，只替换方法返回值
//    3. getter 内先取原值（用于诊断弹窗），再返回目标值
//    4. 只对步数类型生效；取不到类型时也返回目标值
//    5. 保留 CMPedometer Hook 兜底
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
static IMP o_sumQuantity = NULL;
static IMP o_query = NULL;
static IMP o_executeQuery = NULL;
static int gHit = 0;

#pragma mark - 弹窗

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

#pragma mark - HKQuantity 构造 / 读数（只用公开 API）

static id wx_countUnit(void) {
    Class uCls = NSClassFromString(@"HKUnit");
    if (!uCls) { return nil; }
    id unit = nil;
    @try {
        unit = ((id (*)(id, SEL))objc_msgSend)(uCls, NSSelectorFromString(@"countUnit"));
    } @catch (NSException *e) { unit = nil; }
    return unit;
}

static id wx_makeStepsQuantity(double steps) {
    Class qCls = NSClassFromString(@"HKQuantity");
    id unit = wx_countUnit();
    if (!qCls || !unit) { return nil; }
    id qty = nil;
    @try {
        qty = ((id (*)(id, SEL, id, double))objc_msgSend)(
                  qCls, NSSelectorFromString(@"quantityWithUnit:doubleValue:"), unit, steps);
    } @catch (NSException *e) { qty = nil; }
    return qty;
}

static double wx_stepsOfQuantity(id qty) {
    if (!qty) { return -1; }
    id unit = wx_countUnit();
    if (!unit) { return -1; }
    double v = -1;
    @try {
        v = ((double (*)(id, SEL, id))objc_msgSend)(
                qty, NSSelectorFromString(@"doubleValueForUnit:"), unit);
    } @catch (NSException *e) { v = -1; }
    return v;
}

static BOOL wx_statisticsIsSteps(id st) {
    id type = nil;
    @try { type = [st valueForKey:@"quantityType"]; } @catch (NSException *e) { type = nil; }
    if (!type) { return YES; }
    NSString *ident = nil;
    @try { ident = [type valueForKey:@"identifier"]; } @catch (NSException *e) { ident = nil; }
    if (![ident isKindOfClass:[NSString class]]) {
        @try { ident = [type description]; } @catch (NSException *e) { ident = nil; }
    }
    if (![ident isKindOfClass:[NSString class]]) { return YES; }
    return [ident containsString:@"StepCount"];
}

#pragma mark - 核心：- [HKStatistics sumQuantity]

static id wx_sumQuantity(id self, SEL _cmd) {
    id orig = nil;
    if (o_sumQuantity) {
        @try { orig = ((id (*)(id, SEL))o_sumQuantity)(self, _cmd); }
        @catch (NSException *e) { orig = nil; }
    }

    if (!wx_statisticsIsSteps(self)) {
        return orig;
    }

    int idx = __sync_add_and_fetch(&gHit, 1);
    NSInteger target = wx_currentSteps();
    id fake = wx_makeStepsQuantity((double)target);

    if (idx <= 2) {
        double origVal = wx_stepsOfQuantity(orig);
        WXP_alertOnce([NSString stringWithFormat:@"sum_%d", idx],
                      @"步数取值已接管",
                      [NSString stringWithFormat:
                       @"第 %d 次读取 sumQuantity\n系统原值：%@\n返回给微信：%ld 步",
                       idx,
                       (origVal < 0 ? @"（空）" : [NSString stringWithFormat:@"%.0f 步", origVal]),
                       (long)target]);
    }

    return fake ? fake : orig;
}

#pragma mark - CMPedometer 兜底

static id wx_makePedometerData(NSDate *start, NSDate *end) {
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
    id d = wx_makePedometerData(from, to);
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

static void wx_executeQuery(id self, SEL _cmd, id query) {
    if (o_executeQuery) {
        ((void (*)(id, SEL, id))o_executeQuery)(self, _cmd, query);
    }
}

#pragma mark - 安装

static void wx_install(void) {
    static BOOL doneHK = NO;
    static BOOL doneCM = NO;

    if (!doneHK) {
        dlopen("/System/Library/Frameworks/HealthKit.framework/HealthKit", RTLD_NOW);

        Class st = NSClassFromString(@"HKStatistics");
        if (st) {
            SEL sel = NSSelectorFromString(@"sumQuantity");
            Method m = class_getInstanceMethod(st, sel);
            if (m) {
                o_sumQuantity = method_setImplementation(m, (IMP)wx_sumQuantity);
                doneHK = YES;
                NSLog(@"[wxsteps] HKStatistics.sumQuantity 已接管");
            } else {
                NSLog(@"[wxsteps] 找不到 sumQuantity");
            }
        }

        Class hk = NSClassFromString(@"HKHealthStore");
        if (hk) {
            Method m = class_getInstanceMethod(hk, @selector(executeQuery:));
            if (m) { o_executeQuery = method_setImplementation(m, (IMP)wx_executeQuery); }
        }
    }

    if (!doneCM) {
        dlopen("/System/Library/Frameworks/CoreMotion.framework/CoreMotion", RTLD_NOW);
        Class cls = NSClassFromString(@"CMPedometer");
        if (cls) {
            Method m = class_getInstanceMethod(cls,
                        @selector(queryPedometerDataFromDate:toDate:withHandler:));
            if (m) {
                o_query = method_setImplementation(m, (IMP)wx_query);
                doneCM = YES;
            }
        }
    }
}

__attribute__((constructor))
static void wxsteps_ctor(void) {
    NSLog(@"[wxsteps] v4 dylib loaded, steps=%ld", (long)wx_currentSteps());

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        WXP_alertOnce(@"boot", @"wxsteps v4 已加载",
                      [NSString stringWithFormat:
                       @"目标步数 %ld\n\n打开「微信运动」并下拉刷新，看是否弹出「步数取值已接管」及系统原值。",
                       (long)wx_currentSteps()]);
    });

    for (int i = 0; i < 20; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ wx_install(); });
    }
}
