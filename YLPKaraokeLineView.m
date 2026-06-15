// YLPKaraokeLineView.m  (v2 — precomputed geometry, O(fragments) per frame)
#import "YLPKaraokeLineView.h"
#import <CoreText/CoreText.h>

@interface YLPKaraokeLineView ()
@property (nonatomic, strong) CALayer      *baseLayer;   // inactive-colour text
@property (nonatomic, strong) CALayer      *fillLayer;   // active-colour text
@property (nonatomic, strong) CAShapeLayer *maskLayer;   // reveals fillLayer

@property (nonatomic, strong) NSTextStorage   *storage;
@property (nonatomic, strong) NSLayoutManager *layout;
@property (nonatomic, strong) NSTextContainer *container;

@property (nonatomic, copy)   NSString *text;
@property (nonatomic, copy)   NSArray<YLPWord *> *words;
@property (nonatomic, strong) UIFont  *font;
@property (nonatomic, assign) NSTextAlignment alignment;
@property (nonatomic, strong) UIColor *inactiveColor;
@property (nonatomic, strong) UIColor *activeColor;
@property (nonatomic, assign) CGSize   renderedForSize;
@property (nonatomic, assign) BOOL      isRTL;
@property (nonatomic, assign) CGPoint   textOrigin;

// Precomputed layout geometry (rebuilt only when text/width changes).
@property (nonatomic, strong) NSArray<NSValue *> *fragRects;        // CGRect per line fragment
@property (nonatomic, strong) NSArray<NSValue *> *fragGlyphRanges;  // NSRange per fragment
@property (nonatomic, strong) NSArray<NSValue *> *fragCharRanges;   // NSRange per fragment

// Active-token search cache.
@property (nonatomic, assign) NSInteger lastTokenIdx;
@property (nonatomic, assign) CGFloat   lastCharFloat;     // monotonic sweep guard
@property (nonatomic, assign) double     lastClampTime;    // detects backward seeks
@end

@implementation YLPKaraokeLineView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = UIColor.clearColor;
        self.userInteractionEnabled = NO;
        self.layer.allowsGroupOpacity = NO;

        _baseLayer = [CALayer layer];
        _fillLayer = [CALayer layer];
        _baseLayer.contentsScale = _fillLayer.contentsScale = UIScreen.mainScreen.scale;
        [self.layer addSublayer:_baseLayer];
        [self.layer addSublayer:_fillLayer];

        _maskLayer = [CAShapeLayer layer];
        _maskLayer.fillColor = UIColor.blackColor.CGColor;
        _fillLayer.mask = _maskLayer;

        _container = [[NSTextContainer alloc] initWithSize:CGSizeZero];
        _container.lineFragmentPadding = 0;
        _container.maximumNumberOfLines = 0;
        _container.lineBreakMode = NSLineBreakByWordWrapping;
        _layout = [NSLayoutManager new];
        [_layout addTextContainer:_container];
        _storage = [NSTextStorage new];
        [_storage addLayoutManager:_layout];
        _renderedForSize = CGSizeZero;
        _lastTokenIdx = 0;
    }
    return self;
}

#pragma mark - Configuration

- (void)setText:(NSString *)text words:(NSArray<YLPWord *> *)words
       template:(NSDictionary<NSAttributedStringKey, id> *)templateAttributes
           font:(UIFont *)font
      alignment:(NSTextAlignment)alignment inactiveColor:(UIColor *)inactiveColor
    activeColor:(UIColor *)activeColor {

    self.text = text ?: @"";
    self.font = font ?: [UIFont systemFontOfSize:24 weight:UIFontWeightBold];
    self.alignment = alignment;
    self.inactiveColor = inactiveColor ?: [UIColor colorWithWhite:1 alpha:0.35];
    self.activeColor   = activeColor   ?: UIColor.whiteColor;
    self.isRTL = [self detectRTL:self.text];
    // Map each syllable onto the FULL displayed line by matching its alphanumeric core
    // left-to-right with a forward-only cursor. This keeps every word on screen (the
    // fetcher now passes the provider's complete line text) while still placing the
    // sweep correctly even when the syllable tokens don't exactly equal the line
    // (apostrophes, parentheses, "(Yeah)", casing). Unmatched syllables are skipped,
    // not dropped, so the rest of the line still sweeps.
    self.words = [self mapWords:words ontoText:self.text];
    self.lastTokenIdx = 0;
    self.lastCharFloat = 0;
    self.lastClampTime = -1;

    // Start from TIDAL's own attributes when available (font, paragraph style, kerning,
    // baseline) so wrapping, line spacing, alignment and letter spacing match the native
    // lyric line exactly; then override the foreground colour (swapped per layer at draw
    // time). Fall back to font + alignment when the native label used a plain string.
    NSMutableDictionary *attrs = templateAttributes.count
        ? [templateAttributes mutableCopy]
        : [NSMutableDictionary dictionary];
    if (!attrs[NSFontAttributeName]) attrs[NSFontAttributeName] = self.font;
    else self.font = attrs[NSFontAttributeName];   // keep our font in sync with native
    NSParagraphStyle *basePara = attrs[NSParagraphStyleAttributeName];
    NSMutableParagraphStyle *para = basePara ? [basePara mutableCopy] : [NSMutableParagraphStyle new];
    para.alignment = self.alignment;                       // honour native left/centre
    para.lineBreakMode = NSLineBreakByWordWrapping;
    attrs[NSParagraphStyleAttributeName] = para;
    attrs[NSForegroundColorAttributeName] = self.activeColor;
    [self.storage setAttributedString:[[NSAttributedString alloc] initWithString:self.text attributes:attrs]];
    self.renderedForSize = CGSizeZero;
    [self setNeedsLayout];
}

- (BOOL)canSweep { return self.words.count > 0 && !self.isRTL; }

// Re-apply font / alignment / colours WITHOUT resetting the sweep or re-resolving
// ranges. Used to mirror the native label's per-line styling — TIDAL renders the
// focused line in a larger, brighter font, so when a line becomes/stops being active
// its native label font changes and we must follow it to match the layout.
- (void)restyleWithFont:(UIFont *)font alignment:(NSTextAlignment)alignment
          inactiveColor:(UIColor *)inactiveColor activeColor:(UIColor *)activeColor {
    if (font) self.font = font;
    self.alignment = alignment;
    if (inactiveColor) self.inactiveColor = inactiveColor;
    if (activeColor)   self.activeColor = activeColor;

    NSMutableParagraphStyle *para = [NSMutableParagraphStyle new];
    para.alignment = self.alignment;
    para.lineBreakMode = NSLineBreakByWordWrapping;
    NSDictionary *attrs = @{ NSFontAttributeName: self.font,
                             NSParagraphStyleAttributeName: para,
                             NSForegroundColorAttributeName: self.activeColor };
    [self.storage setAttributedString:[[NSAttributedString alloc] initWithString:self.text attributes:attrs]];
    self.renderedForSize = CGSizeZero;     // force re-layout + re-render at the new font
    [self setNeedsLayout];
    [self layoutIfNeeded];
    // Re-apply the current sweep position against the new geometry (no reset).
    [self applyMaskUpToCharFloat:self.lastCharFloat];
}

- (UIFont *)currentFont { return self.font; }

#pragma mark - Layout, render & geometry

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    self.baseLayer.frame = b; self.fillLayer.frame = b;
    if (!CGSizeEqualToSize(b.size, self.renderedForSize) && b.size.width > 1) {
        self.container.size = CGSizeMake(b.size.width, CGFLOAT_MAX);
        [self.layout ensureLayoutForTextContainer:self.container];
        self.textOrigin = [self computeTextOrigin];
        [self buildGeometry];
        [self renderTextLayers];
        self.renderedForSize = b.size;
    }
}

- (CGPoint)computeTextOrigin {
    CGRect used = [self.layout usedRectForTextContainer:self.container];
    CGFloat y = (self.bounds.size.height - used.size.height) * 0.5 - used.origin.y;
    return CGPointMake(0, MAX(0, y));
}

// One-time per (text,width): cache each line fragment's rect + glyph/char ranges so
// the per-frame mask is just a union of cached rects plus one O(1) glyph lookup.
- (void)buildGeometry {
    NSMutableArray *rects = [NSMutableArray array];
    NSMutableArray *gr = [NSMutableArray array];
    NSMutableArray *cr = [NSMutableArray array];
    NSRange full = [self.layout glyphRangeForTextContainer:self.container];
    [self.layout enumerateLineFragmentsForGlyphRange:full
                                          usingBlock:^(CGRect rect, CGRect usedRect, NSTextContainer *c,
                                                       NSRange glyphRange, BOOL *stop) {
        [rects addObject:[NSValue valueWithCGRect:rect]];
        [gr addObject:[NSValue valueWithRange:glyphRange]];
        NSRange chRange = [self.layout characterRangeForGlyphRange:glyphRange actualGlyphRange:NULL];
        [cr addObject:[NSValue valueWithRange:chRange]];
    }];
    self.fragRects = rects; self.fragGlyphRanges = gr; self.fragCharRanges = cr;
}

- (void)renderTextLayers {
    CGSize size = self.bounds.size;
    if (size.width < 1 || size.height < 1) return;
    NSRange glyphs = [self.layout glyphRangeForTextContainer:self.container];
    CGPoint origin = self.textOrigin;

    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
    fmt.opaque = NO;
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];

    UIImage *(^render)(UIColor *) = ^UIImage *(UIColor *c) {
        [self.storage addAttribute:NSForegroundColorAttributeName value:c range:NSMakeRange(0, self.storage.length)];
        return [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            [self.layout drawGlyphsForGlyphRange:glyphs atPoint:origin];
        }];
    };
    self.baseLayer.contents = (id)render(self.inactiveColor).CGImage;
    self.fillLayer.contents = (id)render(self.activeColor).CGImage;
    [self.storage addAttribute:NSForegroundColorAttributeName value:self.activeColor range:NSMakeRange(0, self.storage.length)];
}

#pragma mark - Fill

- (void)setFullyFilled:(BOOL)filled {
    // Leaving the active state: clear the monotonic memory so the next time this view
    // becomes active (after reuse or re-activation) it sweeps from the correct point.
    self.lastCharFloat = filled ? (CGFloat)self.text.length : 0;
    self.lastClampTime = -1;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    self.maskLayer.path = filled ? [UIBezierPath bezierPathWithRect:self.bounds].CGPath
                                 : [UIBezierPath bezierPath].CGPath;
    [CATransaction commit];
}

- (CGFloat)updateFillForTime:(double)t granularity:(YLPKaraokeGranularity)gran {
    if (![self canSweep]) {
        // Active line but no left-to-right sweep available (RTL, or no resolvable
        // tokens): show it fully bright as a line-level highlight rather than leaving
        // it dim. Guarded so we don't rebuild the mask path every frame.
        if (self.lastCharFloat < (CGFloat)self.text.length) [self setFullyFilled:YES];
        return 1.0;
    }
    NSArray<YLPWord *> *tokens = (gran == YLPKaraokeSyllable) ? self.words : [self mergedWords];
    CGFloat cf = [self filledCharFloatForTime:t tokens:tokens];

    // Monotonic guard: within a line the sweep only moves forward. Tiny backward
    // jitter from the audio clock is suppressed; a real backward seek (time drops)
    // releases the guard so the line can re-fill from the new position.
    if (t + 1e-4 < self.lastClampTime) {
        self.lastCharFloat = 0;          // backward seek -> allow reset
    } else if (cf < self.lastCharFloat) {
        cf = self.lastCharFloat;         // jitter -> hold
    }
    self.lastCharFloat = cf;
    self.lastClampTime = t;

    [self applyMaskUpToCharFloat:cf];
    NSUInteger len = self.text.length;
    return len ? MIN(1.0, cf / (CGFloat)len) : 0;
}

- (CGFloat)filledCharFloatForTime:(double)t tokens:(NSArray<YLPWord *> *)tokens {
    NSInteger n = tokens.count;
    if (n == 0) return 0;
    if (t < tokens[0].startTime) { self.lastTokenIdx = 0; return (CGFloat)tokens[0].range.location; }

    // Search from the cached index (forwards or backwards) — O(1) amortised.
    NSInteger i = MIN(MAX(self.lastTokenIdx, 0), n - 1);
    while (i + 1 < n && t >= tokens[i + 1].startTime) i++;
    while (i > 0 && t < tokens[i].startTime) i--;
    self.lastTokenIdx = i;

    YLPWord *active = tokens[i];
    double span = active.endTime - active.startTime;
    double frac = span > 0 ? (t - active.startTime) / span : 1.0;
    frac = MAX(0.0, MIN(1.0, frac));
    if (t >= active.endTime) {
        NSUInteger end = active.range.location + active.range.length;
        if (i + 1 < n) end = tokens[i + 1].range.location;   // fill trailing space to next token
        return (CGFloat)end;
    }
    return (CGFloat)active.range.location + (CGFloat)active.range.length * (CGFloat)frac;
}

// O(fragments): union full fragments before the cursor + one partial rect, +1 glyph lookup.
- (void)applyMaskUpToCharFloat:(CGFloat)cf {
    NSUInteger len = self.text.length;
    if (len == 0 || self.fragRects.count == 0) { [self setFullyFilled:NO]; return; }
    cf = MAX(0, MIN((CGFloat)len, cf));
    NSUInteger whole = (NSUInteger)floor(cf);
    CGFloat frac = cf - (CGFloat)whole;
    CGPoint o = self.textOrigin;

    // locate the fragment that holds char `whole` (or the last fragment if at end)
    NSInteger fi = self.fragRects.count - 1;
    if (whole < len) {
        for (NSInteger k = 0; k < (NSInteger)self.fragCharRanges.count; k++) {
            NSRange ch = [self.fragCharRanges[k] rangeValue];
            if (whole < ch.location + ch.length) { fi = k; break; }
        }
    }

    UIBezierPath *path = [UIBezierPath bezierPath];
    for (NSInteger k = 0; k < fi; k++) {
        CGRect fr = [self.fragRects[k] CGRectValue];
        [path appendPath:[UIBezierPath bezierPathWithRect:CGRectOffset(fr, o.x, o.y)]];
    }
    CGRect frag = [self.fragRects[fi] CGRectValue];
    CGFloat revealRight;
    if (whole >= len) {
        revealRight = CGRectGetMaxX(frag);
    } else {
        NSUInteger g = [self.layout glyphIndexForCharacterAtIndex:whole];
        CGPoint loc = [self.layout locationForGlyphAtIndex:g];
        CGFloat charLeft = frag.origin.x + loc.x;
        NSRange fg = [self.fragGlyphRanges[fi] rangeValue];
        CGFloat nextX = (g + 1 < fg.location + fg.length)
            ? frag.origin.x + [self.layout locationForGlyphAtIndex:(g + 1)].x
            : CGRectGetMaxX(frag);
        revealRight = charLeft + (nextX - charLeft) * frac;
    }
    CGRect reveal = CGRectMake(frag.origin.x, frag.origin.y,
                               MAX(0, revealRight - frag.origin.x), frag.size.height);
    [path appendPath:[UIBezierPath bezierPathWithRect:CGRectOffset(reveal, o.x, o.y)]];

    [CATransaction begin]; [CATransaction setDisableActions:YES];
    self.maskLayer.path = path.CGPath;
    [CATransaction commit];
}

#pragma mark - tokens & ranges

- (NSArray<YLPWord *> *)mergedWords {
    if (self.words.count == 0) return self.words;
    NSCharacterSet *ws = [NSCharacterSet whitespaceCharacterSet];
    NSMutableArray<YLPWord *> *out = [NSMutableArray array];
    YLPWord *cur = nil;
    BOOL prevEndedSpace = NO;
    for (YLPWord *s in self.words) {
        BOOL leadSpace = s.text.length && [ws characterIsMember:[s.text characterAtIndex:0]];
        // New word when: first token, this syllable starts with space, or the previous
        // syllable ended with space (mirrors the web renderer's word grouping exactly).
        BOOL newWord = (cur == nil) || leadSpace || prevEndedSpace;
        if (newWord) {
            cur = [YLPWord word:s.text start:s.startTime end:s.endTime background:s.isBackground];
            cur.range = s.range; [out addObject:cur];
        } else {
            cur.endTime = s.endTime;
            cur.range = NSMakeRange(cur.range.location,
                                    (s.range.location + s.range.length) - cur.range.location);
        }
        prevEndedSpace = s.text.length && [ws characterIsMember:[s.text characterAtIndex:s.text.length-1]];
    }
    return out;
}

- (NSArray<YLPWord *> *)resolveRanges:(NSArray<YLPWord *> *)words inText:(NSString *)text {
    if (words.count == 0 || text.length == 0) return nil;
    NSMutableArray<YLPWord *> *out = [NSMutableArray arrayWithCapacity:words.count];
    NSUInteger cursor = 0; BOOL allFound = YES;
    for (YLPWord *w in words) {
        NSString *tok = [w.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSRange found = NSMakeRange(NSNotFound, 0);
        if (tok.length && cursor <= text.length)
            found = [text rangeOfString:tok options:0 range:NSMakeRange(cursor, text.length - cursor)];
        YLPWord *c = [YLPWord word:w.text start:w.startTime end:w.endTime background:w.isBackground];
        if (found.location != NSNotFound) { c.range = found; cursor = found.location + found.length; }
        else { allFound = NO; c.range = NSMakeRange(MIN(cursor, text.length), 0); }
        [out addObject:c];
    }
    if (!allFound) {
        NSUInteger n = out.count, len = text.length;
        for (NSUInteger i = 0; i < n; i++) {
            NSUInteger loc = (NSUInteger)llround((double)len * i / n);
            NSUInteger end = (NSUInteger)llround((double)len * (i + 1) / n);
            out[i].range = NSMakeRange(loc, end - loc);
        }
    }
    return out;
}

// Map provider syllables onto the displayed full text by matching alphanumeric cores
// with a forward-only cursor. Returns copies with .range set into `text`. Syllables that
// can't be located keep a zero-length range at the cursor (they simply don't advance the
// fill) so the rest of the line still sweeps and no words are lost. Handles repeats
// (forward cursor), punctuation and casing (alphanumeric comparison).
- (NSArray<YLPWord *> *)mapWords:(NSArray<YLPWord *> *)words ontoText:(NSString *)text {
    if (words.count == 0 || text.length == 0) return @[];
    NSCharacterSet *alnum = [NSCharacterSet alphanumericCharacterSet];
    NSUInteger n = text.length;
    unichar *buf = (unichar *)malloc(sizeof(unichar) * n);
    [text getCharacters:buf range:NSMakeRange(0, n)];
    NSMutableString *proj = [NSMutableString stringWithCapacity:n];   // alnum projection
    NSUInteger *idxMap = (NSUInteger *)malloc(sizeof(NSUInteger) * (n + 1));  // proj pos -> text idx
    NSUInteger pc = 0;
    for (NSUInteger k = 0; k < n; k++) {
        if ([alnum characterIsMember:buf[k]]) {
            idxMap[pc++] = k;
            [proj appendString:[[NSString stringWithCharacters:&buf[k] length:1] lowercaseString]];
        }
    }
    free(buf);

    NSMutableArray<YLPWord *> *out = [NSMutableArray arrayWithCapacity:words.count];
    NSUInteger cursor = 0;   // position in the alnum projection
    for (YLPWord *w in words) {
        NSString *core = [self alnumCore:w.text];
        YLPWord *c = [YLPWord word:w.text start:w.startTime end:w.endTime background:w.isBackground];
        if (core.length == 0) {
            c.range = NSMakeRange((cursor < pc) ? idxMap[cursor] : n, 0);
        } else {
            NSRange found = NSMakeRange(NSNotFound, 0);
            if (cursor <= proj.length)
                found = [proj rangeOfString:core options:0 range:NSMakeRange(cursor, proj.length - cursor)];
            if (found.location != NSNotFound) {
                NSUInteger startIdx = idxMap[found.location];
                NSUInteger lastAln  = found.location + found.length - 1;
                NSUInteger endIdx   = (lastAln < pc) ? idxMap[lastAln] + 1 : n;
                c.range = NSMakeRange(startIdx, endIdx - startIdx);
                cursor  = found.location + found.length;
            } else {
                c.range = NSMakeRange((cursor < pc) ? idxMap[cursor] : n, 0);
            }
        }
        [out addObject:c];
    }
    free(idxMap);
    return out;
}

- (NSString *)alnumCore:(NSString *)s {
    if (s.length == 0) return @"";
    NSCharacterSet *alnum = [NSCharacterSet alphanumericCharacterSet];
    NSUInteger n = s.length;
    unichar *buf = (unichar *)malloc(sizeof(unichar) * n);
    [s getCharacters:buf range:NSMakeRange(0, n)];
    NSMutableString *o = [NSMutableString stringWithCapacity:n];
    for (NSUInteger k = 0; k < n; k++)
        if ([alnum characterIsMember:buf[k]])
            [o appendString:[[NSString stringWithCharacters:&buf[k] length:1] lowercaseString]];
    free(buf);
    return o;
}

- (BOOL)detectRTL:(NSString *)s {
    if (s.length == 0) return NO;
    static NSCharacterSet *rtl; static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *m = [NSMutableCharacterSet new];
        [m addCharactersInRange:NSMakeRange(0x0590, 0x05FF - 0x0590)];
        [m addCharactersInRange:NSMakeRange(0x0600, 0x06FF - 0x0600)];
        [m addCharactersInRange:NSMakeRange(0x0750, 0x077F - 0x0750)];
        [m addCharactersInRange:NSMakeRange(0xFB50, 0xFDFF - 0xFB50)];
        [m addCharactersInRange:NSMakeRange(0xFE70, 0xFEFF - 0xFE70)];
        rtl = m;
    });
    return [s rangeOfCharacterFromSet:rtl].location != NSNotFound;
}

@end
