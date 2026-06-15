// YLPModel+Words.m
#import "YLPModel+Words.h"
#import <objc/runtime.h>

@implementation YLPWord
+ (instancetype)word:(NSString *)text start:(double)s end:(double)e background:(BOOL)bg {
    YLPWord *w = [YLPWord new];
    w.text = text ?: @"";
    w.startTime = s;
    w.endTime = MAX(e, s);   // never negative-length
    w.isBackground = bg;
    w.range = NSMakeRange(NSNotFound, 0);
    return w;
}
@end

// Category storage via associated object keeps YLPLine.h (the line-only model) clean.
@implementation YLPLine (Words)
- (void)setWords:(NSArray<YLPWord *> *)words {
    objc_setAssociatedObject(self, @selector(words), words, OBJC_ASSOCIATION_COPY_NONATOMIC);
}
- (NSArray<YLPWord *> *)words {
    return objc_getAssociatedObject(self, @selector(words));
}
- (BOOL)hasWords {
    return self.words.count > 0;
}
@end
