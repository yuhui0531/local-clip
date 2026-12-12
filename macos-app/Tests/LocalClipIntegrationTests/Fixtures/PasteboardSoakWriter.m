#import <AppKit/AppKit.h>
#import <stdio.h>
#import <stdlib.h>
#import <unistd.h>

// 独立进程只向指定私有命名板连续写入带序号文本并记录世代，by AI.Coding。
int main(int argc, const char *argv[]) {
    // 旧的万次压力测试仍全速写入；事件专项可指定每次写入前等待的微秒数。
    if (argc < 4 || argc > 7) return 2;
    const int interval = argc >= 5 ? atoi(argv[4]) : 0;
    const int base = argc >= 6 ? atoi(argv[5]) : 0;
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
                if (interval > 0) usleep(interval);
                [board clearContents];
                if (![board writeObjects:@[item]]) {
                    fprintf(stderr, "private named pasteboard write failed at input %d\n", index);
                    fclose(receipts);
                    return 4;
                }
                // 仅记录私有板写入世代，跳过事件无需读取正文即可对应输入，by AI.Coding。
                fprintf(receipts, "%d %ld\n", index, (long)board.changeCount);
            }
            if ((index + 1) % 100 == 0) usleep(1000);
        }
        fclose(receipts);
        printf("%d\n", count);
        return 0;
    }
}
