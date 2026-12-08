//
//  wxsteps.m —— 微信步数注入 dylib（TrollFools / TrollStore 用）
//
//  目标进程：微信（com.tencent.xin）
//  手法：Hook CoreMotion 的 CMPedometer（iOS 计步协处理器接口），
//        让微信查询 / 订阅步数时直接拿到我们给的值，绕开健康 App 与所有授权。
//
//  编译：xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=15.0 \
//          -dynamiclib -fno-objc-arc -O2 \
//          -framework Foundation -framework CoreMotion \
//          -install_name @executable_path/Frameworks/wxsteps.dylib \
//          -o wxsteps.dylib wxsteps.m
//
//  可调数值：默认 20005。若设备上存在
//        /var/mobile/Library/Preferences/wxsteps.txt
//        则读其中的整数作为步数（1 ~ 199999）。
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <dispatch/dispatch.h>

#define WX_DEFAULT_STEPS 20005

static NSInteger gSteps = WX_DEFAULT_STEPS;
static void (^gUpdateHandler)(id, NSError *) = nil;
static NSDate *gUpdateStart = nil;
static dispatch_source_t gTimer = nil;

// 原始实现（Hook 失败时回退用）
static IMP o_query = NULL;
static IMP o_start = NULL;
static IMP o_stop  = NULL;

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
        if (v > 0 && v < 200000) {
            cached = v;
        }
    }
    return cached;
}

#pragma mark - 伪造 CMPedometerData

static id wx_makeData(NSDate *start, NSDate *end) {
    Class cls = NSClassFromString(@"CMPedometerData");
    if (!cls) {
        return nil;
    }
    id d = [[cls alloc] init];
    NSInteger n = wx_currentSteps();
    @try {
        [d setValue:@(n)            forKey:@"numberOfSteps"];
        [d setValue:@(n * 0.72)     forKey:@"distance"];
        [d setValue:@(n / 1200.0)   forKey:@"floorsAscended"];
        [d setValue:@(0)            forKey:@"floorsDescended"];
        [d setValue:(start ? start : [NSDate date]) forKey:@"startDate"];
        [d setValue:(end   ? end   : [NSDate date]) forKey:@"endDate"];
    } @catch (NSException *e) {
        NSLog(@"[wxsteps] KVC 失败：%@", e.reason);
    }
    return d;
}

#pragma mark - Hook 实现

// -[CMPedometer queryPedometerDataFromDate:toDate:withHandler:]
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
    if (!handler) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        handler(d, nil);
    });
}

// -[CMPedometer startUpdatesFromDate:withHandler:]
static void wx_start(id self, SEL _cmd, NSDate *from,
                     void (^handler)(id, NSError *)) {
    gUpdateHandler = [handler copy];
    gUpdateStart = (from ? from : [NSDate date]);
    if (!handler) {
        return;
    }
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

// -[CMPedometer stopPedometerUpdates]
static void wx_stop(id self, SEL _cmd) {
    gUpdateHandler = nil;
    if (o_stop) {
        ((void (*)(id, SEL))o_stop)(self, _cmd);
    }
}

// +[CMPedometer isStepCountingAvailable] 等能力查询
static BOOL wx_yes(id self, SEL _cmd) {
    return YES;
}

// +[CMPedometer authorizationStatus] → 3 = authorized
static NSInteger wx_authorized(id self, SEL _cmd) {
    return 3;
}

#pragma mark - 安装

static void wx_install(void) {
    static BOOL done = NO;
    if (done) {
        return;
    }
    dlopen("/System/Library/Frameworks/CoreMotion.framework/CoreMotion", RTLD_NOW);
    Class cls = NSClassFromString(@"CMPedometer");
    if (!cls) {
        NSLog(@"[wxsteps] 未找到 CMPedometer，稍后重试");
        return;
    }
    done = YES;

    Method m = NULL;
    SEL s = NULL;

    s = @selector(queryPedometerDataFromDate:toDate:withHandler:);
    m = class_getInstanceMethod(cls, s);
    if (m) {
        o_query = method_setImplementation(m, (IMP)wx_query);
        NSLog(@"[wxsteps] hooked queryPedometerData");
    }

    s = @selector(startUpdatesFromDate:withHandler:);
    m = class_getInstanceMethod(cls, s);
    if (m) {
        o_start = method_setImplementation(m, (IMP)wx_start);
        NSLog(@"[wxsteps] hooked startUpdates");
    }

    s = @selector(stopPedometerUpdates);
    m = class_getInstanceMethod(cls, s);
    if (m) {
        o_stop = method_setImplementation(m, (IMP)wx_stop);
        NSLog(@"[wxsteps] hooked stopUpdates");
    }

    s = @selector(isStepCountingAvailable);
    m = class_getClassMethod(cls, s);
    if (m) {
        method_setImplementation(m, (IMP)wx_yes);
    }

    s = @selector(isDistanceAvailable);
    m = class_getClassMethod(cls, s);
    if (m) {
        method_setImplementation(m, (IMP)wx_yes);
    }

    s = @selector(isFloorCountingAvailable);
    m = class_getClassMethod(cls, s);
    if (m) {
        method_setImplementation(m, (IMP)wx_yes);
    }

    s = @selector(authorizationStatus);
    m = class_getClassMethod(cls, s);
    if (m) {
        method_setImplementation(m, (IMP)wx_authorized);
    }

    NSLog(@"[wxsteps] 安装完成，目标步数 %ld", (long)wx_currentSteps());
}

__attribute__((constructor))
static void wxsteps_ctor(void) {
    // CoreMotion 可能尚未加载，分几个时间点反复尝试安装
    for (int i = 0; i < 6; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            wx_install();
        });
    }
}
