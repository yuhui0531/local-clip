#import <AppKit/AppKit.h>
#import <mach/mach_time.h>
#import <stdio.h>
#import <stdlib.h>
#import <time.h>
#import <unistd.h>

// 独立进程只向指定私有命名板连续写入带序号文本并记录世代，by AI.Coding。
int main(int argc, const char *argv[]) {
    // 旧的万次压力测试仍全速写入；事件专项可指定每次写入前等待的微秒数。
    if (argc < 4 || argc > 7) return 2;
    const int interval = argc >= 5 ? atoi(argv[4]) : 0;
    const int base = argc >= 6 ? atoi(argv[5]) : 0;
    const bool timedReceipts = getenv("LOCALCLIP_CAPTURE_MATRIX_TIMED_RECEIPTS") != NULL;
    if (interval < 0 || interval > 1000000) return 2;
    @autoreleasepool {
        NSApplicationLoad();
        const int count = atoi(argv[2]);
        // 混合复制测试直接使用测试生成的原始表示，保留旧压力测试的纯文本格式和计数收据。
        NSArray<NSDictionary<NSString *, NSData *> *> *fixtures = nil;
        if (argc == 7) {
            fixtures = [NSArray arrayWithContentsOfURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[6]]] error:nil];
            if (fixtures == nil || fixtures.count != count) return 2;
        }
        FILE *receipts = fopen(argv[3], "w");
        if (receipts == NULL) return 2;
        NSPasteboard *board = [NSPasteboard pasteboardWithName:[NSString stringWithUTF8String:argv[1]]];
        uint64_t intervalTicks = 0;
        uint64_t lastCompletion = 0;
        if (timedReceipts) {
            mach_timebase_info_data_t timebase;
            if (mach_timebase_info(&timebase) != KERN_SUCCESS) { fclose(receipts); return 5; }
            intervalTicks = (uint64_t)interval * 1000 * timebase.denom / timebase.numer;
            lastCompletion = mach_absolute_time();
        }
        for (int index = 0; index < count; index++) {
            @autoreleasepool {
                NSPasteboardItem *item = [[NSPasteboardItem alloc] init];
                if (fixtures) {
                    NSDictionary<NSString *, NSData *> *values = fixtures[index];
                    for (NSString *type in values) {
                        if (![item setData:values[type] forType:type]) { fclose(receipts); return 3; }
                    }
                } else {
                    [item setString:[NSString stringWithFormat:@"LOCALCLIP-SOAK-%05d", base + index] forType:NSPasteboardTypeString];
                }
                if (timedReceipts) {
                    // 从上一笔实际写完计时，系统睡眠合并与准备数据不会造成追赶式的短间隔。
                    const uint64_t deadline = lastCompletion + intervalTicks;
                    if (mach_absolute_time() < deadline && mach_wait_until(deadline) != KERN_SUCCESS) {
                        fclose(receipts);
                        return 5;
                    }
                } else if (interval > 0) {
                    usleep(interval);
                }
                [board clearContents];
                if (![board writeObjects:@[item]]) {
                    fprintf(stderr, "private named pasteboard write failed at input %d\n", index);
                    fclose(receipts);
                    return 4;
                }
                // 仅记录私有板写入世代，跳过事件无需读取正文即可对应输入，by AI.Coding。
                if (timedReceipts) {
                    lastCompletion = mach_absolute_time();
                    fprintf(receipts, "%d %llu %ld\n", index,
                            (unsigned long long)clock_gettime_nsec_np(CLOCK_UPTIME_RAW), (long)board.changeCount);
                } else {
                    fprintf(receipts, "%d %ld\n", index, (long)board.changeCount);
                }
            }
            if ((index + 1) % 100 == 0) usleep(1000);
        }
        fclose(receipts);
        printf("%d\n", count);
        return 0;
    }
}
