#pragma once
#import <Foundation/Foundation.h>
#include <stdbool.h>
#include <stdint.h>

// 主队列注册、解除单个监听者；不支持的运行时返回 false。
bool LCStartPasteboardEvents(id _Nonnull owner, void (^ _Nonnull handler)(void));
// 主队列注册到指定队列（queue 为 NULL 时使用主队列）；返回非零令牌，失败返回 0。
uint64_t LCStartPasteboardEventsOnQueue(id _Nonnull owner, dispatch_queue_t _Nullable queue, void (^ _Nonnull handler)(void));
void LCStopPasteboardEvents(id _Nonnull owner);
// 线程安全按令牌解除监听，不等待工作队列完成在途回调。
void LCInvalidatePasteboardEventToken(uint64_t token);
