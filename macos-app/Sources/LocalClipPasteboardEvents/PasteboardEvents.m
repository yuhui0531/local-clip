// pboard 对本进程缓存的失效提示只负责唤醒采集；正文与世代仍通过 NSPasteboard 校验。
#import "LocalClipPasteboardEvents.h"
#import <objc/runtime.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <string.h>

#if !__has_feature(objc_arc)
#error LocalClipPasteboardEvents requires ARC
#endif

typedef void (*SetChangeCount)(__unsafe_unretained id, SEL, int);
static _Atomic(SetChangeCount) original;
static atomic_bool listening;
static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
static dispatch_source_t activeSource;
static uint64_t activeToken;
// 仅在主队列读写，用于安装检查与单监听者约束。
static bool installed;
static uint64_t nextToken;
static __weak id subscriber;

static void setChangeCount(__unsafe_unretained id receiver, SEL selector, int count) {
    atomic_load_explicit(&original, memory_order_acquire)(receiver, selector, count);
    if (count < 0 && atomic_load_explicit(&listening, memory_order_acquire)) {
        os_unfair_lock_lock(&lock);
        dispatch_source_t source = activeSource;
        if (source) dispatch_source_merge_data(source, 1);
        os_unfair_lock_unlock(&lock);
    }
}

static bool install(void) {
    if (installed) return true;
    Class cache = NSClassFromString(@"_CFPasteboardCache");
    if (!cache) return false;
    SEL selector = sel_registerName("setChangeCount:");
    Method method = class_getInstanceMethod(cache, selector);
    if (!method || method == class_getInstanceMethod(class_getSuperclass(cache), selector)) return false;
    const char *types = method_getTypeEncoding(method);
    if (!types || strcmp(types, "v20@0:8i16") != 0) return false;

    SetChangeCount previous = (SetChangeCount)method_getImplementation(method);
    if (!previous) return false;
    atomic_store_explicit(&original, previous, memory_order_release);
    IMP displaced = method_setImplementation(method, (IMP)setChangeCount);
    if (displaced && displaced != (IMP)previous && displaced != (IMP)setChangeCount) {
        atomic_store_explicit(&original, (SetChangeCount)displaced, memory_order_release);
    }
    installed = true;
    return true;
}

uint64_t LCStartPasteboardEventsOnQueue(id owner, dispatch_queue_t queue, void (^handler)(void)) {
    dispatch_assert_queue(dispatch_get_main_queue());
    if (!owner || !handler || subscriber || !install()) return 0;
    dispatch_queue_t target = queue ?: dispatch_get_main_queue();
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_ADD, 0, 0, target);
    if (!source) return 0;

    uint64_t token = ++nextToken;
    if (token == 0) token = ++nextToken;
    void (^copied)(void) = [handler copy];
    if (!queue) {
        __weak id weakOwner = owner;
        dispatch_source_set_event_handler(source, ^{
            if (!weakOwner) {
                LCInvalidatePasteboardEventToken(token);
                return;
            }
            os_unfair_lock_lock(&lock);
            bool valid = (activeToken == token);
            os_unfair_lock_unlock(&lock);
            if (!valid) return;
            copied();
        });
    } else {
        dispatch_source_set_event_handler(source, ^{
            os_unfair_lock_lock(&lock);
            bool valid = (activeToken == token);
            os_unfair_lock_unlock(&lock);
            if (!valid) return;
            copied();
        });
    }
    dispatch_activate(source);

    os_unfair_lock_lock(&lock);
    dispatch_source_t previous = activeSource;
    activeToken = token;
    activeSource = source;
    os_unfair_lock_unlock(&lock);
    if (previous) dispatch_source_cancel(previous);

    subscriber = owner;
    atomic_store_explicit(&listening, true, memory_order_release);
    return token;
}

bool LCStartPasteboardEvents(id owner, void (^handler)(void)) {
    return LCStartPasteboardEventsOnQueue(owner, nil, handler) != 0;
}

void LCStopPasteboardEvents(id owner) {
    dispatch_assert_queue(dispatch_get_main_queue());
    if (subscriber != owner) return;
    subscriber = nil;
    atomic_store_explicit(&listening, false, memory_order_release);
    os_unfair_lock_lock(&lock);
    dispatch_source_t previous = activeSource;
    activeSource = nil;
    activeToken = 0;
    os_unfair_lock_unlock(&lock);
    if (previous) dispatch_source_cancel(previous);
}

void LCInvalidatePasteboardEventToken(uint64_t token) {
    if (token == 0) return;
    os_unfair_lock_lock(&lock);
    dispatch_source_t previous = nil;
    if (activeToken == token) {
        previous = activeSource;
        activeSource = nil;
        activeToken = 0;
        atomic_store_explicit(&listening, false, memory_order_release);
    }
    os_unfair_lock_unlock(&lock);
    if (previous) dispatch_source_cancel(previous);
}
