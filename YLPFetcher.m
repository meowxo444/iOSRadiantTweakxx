#import "YLPFetcher.h"
#import "YLPModel+Words.h"   // word/syllable timing retained from providers

// ---- Configuration mirrored from the userscript (v4.3.0-tidal3) ----

static NSArray<NSString *> *KPoeServers(void) {
    return @[ @"https://lyricsplus.binimum.org",
              @"https://lyricsplus-seven.vercel.app",
              @"https://lyricsplus.prjktla.workers.dev",
              @"https://lyrics-plus-backend.vercel.app" ];
}
static NSString *const kKPoeSourceOrder    = @"musixmatch-word,apple,musixmatch,lyricsplus,spotify,qq,deezer";

static NSString *const kRadiantPlatform    = @"YouLy+ TIDAL";
static NSString *const kRadiantTokenId      = @"58hy4s86";
static NSString *const kRadiantToken        = @"xjehy2lfg5h5mjwotoxrcqugam";
// { url, needsAuth }. No-auth endpoint preferred (token may rot), auth as backup.
// Order matches the userscript: atomix (auth) then kineticsand (no auth).
static NSArray<NSDictionary *> *RadiantEndpoints(void) {
    return @[ @{ @"url": @"https://api.atomix.one/rl-api",       @"auth": @YES },
              @{ @"url": @"https://rl-api.kineticsand.net/lyrics", @"auth": @NO  } ];
}

static NSString *const kLRCLibGet    = @"https://lrclib.net/api/get";
static NSString *const kLRCLibSearch = @"https://lrclib.net/api/search";

static const NSTimeInterval kRequestTimeout = 8.0;   // CONFIG.FETCH_TIMEOUT_MS

#pragma mark - small string helpers (ports of the userscript utilities)

static NSString *YLPTrim(NSString *s) {
    return [(s ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSString *YLPNormalizeForCompare(NSString *s) {
    NSString *out = [(s ?: @"") lowercaseString];
    out = [out stringByReplacingOccurrencesOfString:@"\u2018" withString:@"'"];
    out = [out stringByReplacingOccurrencesOfString:@"\u2019" withString:@"'"];
    out = [out stringByReplacingOccurrencesOfString:@"\u201C" withString:@"\""];
    out = [out stringByReplacingOccurrencesOfString:@"\u201D" withString:@"\""];
    NSArray *parts = [out componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSMutableArray *kept = [NSMutableArray array];
    for (NSString *p in parts) if (p.length) [kept addObject:p];
    return [kept componentsJoinedByString:@" "];
}

// stripFeaturing: remove "(feat. …)", "(ft. …)", "(with …)", "(prod. …)" and [..] variants.
static NSString *YLPStripFeaturing(NSString *title) {
    static NSRegularExpression *re = nil; static dispatch_once_t once;
    dispatch_once(&once, ^{
        re = [NSRegularExpression regularExpressionWithPattern:
              @"\\s*[\\(\\[](?:feat\\.|ft\\.|with|prod\\.).*?[\\)\\]]\\s*"
              options:NSRegularExpressionCaseInsensitive error:nil];
    });
    NSString *t = title ?: @"";
    NSString *out = [re stringByReplacingMatchesInString:t options:0 range:NSMakeRange(0, t.length) withTemplate:@" "];
    return YLPTrim(out);
}

static BOOL YLPIsGapText(NSString *t) {
    NSString *x = YLPTrim(t);
    return x.length == 0 || [x isEqualToString:@"\u266A"] /* ♪ */
        || [x isEqualToString:@"..."] || [x isEqualToString:@"\u2026"] /* … */;
}

static NSString *YLPURLEncode(NSString *s) {
    NSCharacterSet *allowed = [NSCharacterSet URLQueryAllowedCharacterSet];
    NSMutableCharacterSet *set = [allowed mutableCopy];
    // be strict — encode &, =, +, space, etc.
    [set removeCharactersInString:@"&=+?/ "];
    return [(s ?: @"") stringByAddingPercentEncodingWithAllowedCharacters:set] ?: @"";
}

#pragma mark -

NSString *const kYLPDefaultsSuite = @"com.aspiro.TIDAL.youlyplus";

@implementation YLPFetcher {
    NSURLSession *_session;
    NSMutableArray<NSURLSessionTask *> *_tasks;   // in-flight tasks for current fetch
    NSInteger _fetchId;
    NSString *_publicIp;                          // cached once for Radiant x-client-ip
    dispatch_queue_t _q;
}

@synthesize preferredSource = _preferredSource;

+ (instancetype)shared {
    static YLPFetcher *inst; static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [self new]; });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.timeoutIntervalForRequest  = kRequestTimeout;
        cfg.timeoutIntervalForResource = kRequestTimeout + 6.0;
        cfg.HTTPAdditionalHeaders = @{ @"User-Agent": @"YouLyPlus-TIDAL/10.0" };
        _session = [NSURLSession sessionWithConfiguration:cfg];
        _tasks   = [NSMutableArray array];
        _q       = dispatch_queue_create("com.youlyplus.fetch", DISPATCH_QUEUE_SERIAL);

        // Load preferred source from NSUserDefaults (mirrors the userscript's
        // localStorage 'preferredSource'). Defaults to "auto".
        NSUserDefaults *def = [[NSUserDefaults alloc] initWithSuiteName:kYLPDefaultsSuite];
        NSString *pref = [def stringForKey:@"preferredSource"];
        _preferredSource = pref.length ? pref : @"auto";
    }
    return self;
}

- (NSString *)preferredSource {
    return _preferredSource.length ? _preferredSource : @"auto";
}

- (void)setPreferredSource:(NSString *)preferredSource {
    _preferredSource = preferredSource.length ? [preferredSource copy] : @"auto";
    NSUserDefaults *def = [[NSUserDefaults alloc] initWithSuiteName:kYLPDefaultsSuite];
    [def setObject:_preferredSource forKey:@"preferredSource"];
}

- (NSInteger)nextFetchId {
    __block NSInteger v;
    dispatch_sync(_q, ^{
        // Bump the id and actively cancel any in-flight tasks (abort-on-change).
        v = ++self->_fetchId;
        for (NSURLSessionTask *t in self->_tasks) [t cancel];
        [self->_tasks removeAllObjects];
    });
    return v;
}

- (void)abort {
    dispatch_sync(_q, ^{
        for (NSURLSessionTask *t in self->_tasks) [t cancel];
        [self->_tasks removeAllObjects];
    });
}

- (BOOL)stillCurrent:(NSInteger)fetchId {
    __block BOOL ok;
    dispatch_sync(_q, ^{ ok = (fetchId == self->_fetchId); });
    return ok;
}

#pragma mark synchronous-style GET (already off main thread)

// Performs a GET and blocks the calling (background) thread until done/timeout.
// Registers the task so abort: can cancel it.
- (NSData *)getURL:(NSString *)urlStr headers:(NSDictionary *)headers fetchId:(NSInteger)fid {
    if (![self stillCurrent:fid]) return nil;
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) return nil;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    for (NSString *k in headers) [req setValue:headers[k] forHTTPHeaderField:k];

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *outData = nil; __block NSInteger status = 0;
    __block NSURLSessionDataTask *task = nil;
    task = [_session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (!err && [resp isKindOfClass:[NSHTTPURLResponse class]]) {
            status = ((NSHTTPURLResponse *)resp).statusCode;
            if (status >= 200 && status < 300) outData = data;
        }
        dispatch_semaphore_signal(sem);
    }];
    dispatch_sync(_q, ^{ if (fid == self->_fetchId) [self->_tasks addObject:task]; });
    [task resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((kRequestTimeout + 2) * NSEC_PER_SEC)));
    dispatch_sync(_q, ^{ [self->_tasks removeObject:task]; });
    return [self stillCurrent:fid] ? outData : nil;
}

- (id)getJSON:(NSString *)urlStr headers:(NSDictionary *)headers fetchId:(NSInteger)fid {
    NSData *d = [self getURL:urlStr headers:headers fetchId:fid];
    if (!d) return nil;
    return [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
}

#pragma mark Radiant public IP (cached once)

- (NSString *)publicIp:(NSInteger)fid {
    if (_publicIp) return _publicIp;
    NSData *d = [self getURL:@"https://api.ipify.org?format=text" headers:nil fetchId:fid];
    NSString *ip = d ? YLPTrim([[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding]) : nil;
    _publicIp = ip.length ? ip : @"null";
    return _publicIp;
}

#pragma mark Provider: KPoe / LyricsPlus

- (YLPResult *)fetchKPoe:(YLPSongInfo *)song fetchId:(NSInteger)fid {
    NSMutableArray<NSString *> *titles = [NSMutableArray arrayWithObject:(song.title ?: @"")];
    NSString *stripped = YLPStripFeaturing(song.title);
    if (stripped.length && ![stripped isEqualToString:song.title]) [titles addObject:stripped];

    for (NSString *title in titles) {
        for (NSString *base in KPoeServers()) {
            if (![self stillCurrent:fid]) return nil;
            NSString *nb = [base hasSuffix:@"/"] ? [base substringToIndex:base.length-1] : base;
            NSMutableString *q = [NSMutableString stringWithFormat:@"title=%@&artist=%@",
                                  YLPURLEncode(title), YLPURLEncode(song.artist ?: @"")];
            if (song.duration > 0) [q appendFormat:@"&duration=%ld", (long)llround(song.duration)];
            if (song.album.length) [q appendFormat:@"&album=%@", YLPURLEncode(song.album)];
            if (song.isrc.length)  [q appendFormat:@"&isrc=%@", YLPURLEncode(song.isrc)];
            [q appendFormat:@"&source=%@", YLPURLEncode(kKPoeSourceOrder)];
            NSString *url = [NSString stringWithFormat:@"%@/v2/lyrics/get?%@", nb, q];
            id d = [self getJSON:url headers:nil fetchId:fid];
            YLPResult *r = [self parseKPoe:d];
            if (r.lines.count) return r;
        }
    }
    return nil;
}


// Build word/syllable tokens from a provider "syllabus" array.
//   syllable: { text, time(ms), duration(ms), isBackground }
// `time` is absolute-ms in some deployments, line-relative in others; auto-detect.


// Build per-syllable tokens AND the displayed line text together, so each token's
// character range is exact by construction (no string-matching, no estimation).
// The provider hands us the line already split into timed syllables; concatenating
// their text *is* the line (this mirrors the web renderer's one-span-per-syllable).
//   syllable: { text, time(ms), duration(ms), isBackground }
//   `time` is absolute-ms in some deployments, line-relative in others; auto-detect.
// Returns the tokens with .range set into *outText, or nil if there are no syllables.
static NSArray<YLPWord *> *YLPBuildSyllables(NSArray *syllabus, double lineStartSec,
                                             NSString * __autoreleasing *outText) {
    if (![syllabus isKindOfClass:[NSArray class]] || syllabus.count == 0) return nil;
    BOOL absolute = NO;
    for (NSDictionary *s in syllabus) {
        if (![s isKindOfClass:[NSDictionary class]]) continue;
        if (s[@"time"]) { absolute = ([s[@"time"] doubleValue] / 1000.0) >= (lineStartSec - 0.05); break; }
    }
    NSMutableArray<YLPWord *> *out = [NSMutableArray arrayWithCapacity:syllabus.count];
    NSMutableString *line = [NSMutableString string];
    for (NSDictionary *s in syllabus) {
        if (![s isKindOfClass:[NSDictionary class]]) continue;
        NSString *txt = [s[@"text"] isKindOfClass:[NSString class]] ? s[@"text"] : @"";
        if (txt.length == 0) continue;
        double tMs = [s[@"time"] doubleValue], durMs = [s[@"duration"] doubleValue];
        double start = absolute ? (tMs/1000.0) : (lineStartSec + tMs/1000.0);
        YLPWord *w = [YLPWord word:txt start:start end:start + MAX(durMs/1000.0,0.0)
                        background:[s[@"isBackground"] boolValue]];
        // Exact range = where this token's text lands in the assembled line.
        w.range = NSMakeRange(line.length, txt.length);
        [line appendString:txt];
        [out addObject:w];
    }
    if (out.count == 0) return nil;
    // Backfill zero-duration tokens to end at the next token's start (word-level payloads).
    for (NSUInteger i=0;i<out.count;i++)
        if (out[i].endTime <= out[i].startTime)
            out[i].endTime = (i+1<out.count) ? out[i+1].startTime : out[i].startTime + 0.4;
    if (outText) *outText = [line copy];
    return out;
}

- (YLPResult *)parseKPoe:(id)json {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    NSArray *lyrics = json[@"lyrics"];
    if (![lyrics isKindOfClass:[NSArray class]] || lyrics.count == 0) return nil;
    NSMutableArray<YLPLine *> *lines = [NSMutableArray array];
    BOOL anyTimed = NO;
    for (NSDictionary *i in lyrics) {
        if (![i isKindOfClass:[NSDictionary class]]) continue;
        double st = [i[@"time"] doubleValue] / 1000.0;   // KPoe ms -> sec
        NSString *text = [i[@"text"] isKindOfClass:[NSString class]] ? i[@"text"] : @"";
        if (st > 0) anyTimed = YES;
        YLPLine *line = [YLPLine new];
        line.startTime = st;
        line.isGap = YLPIsGapText(text);
        line.text  = line.isGap ? @"" : YLPTrim(text);
        if (!line.isGap) {
            // Keep the provider's FULL line text as the display text (never lose words)
            // and attach the syllables. YLPKaraokeLineView maps each syllable onto this
            // full text by alphanumeric matching, so partial or punctuation-divergent
            // syllabi still sweep what they can without dropping any words or the whole
            // line's word timing. (Previously a strict reconstruct-check set words=nil,
            // which silently disabled the sweep on most real songs.)
            line.words = YLPBuildSyllables(i[@"syllabus"], st, NULL);
        }
        [lines addObject:line];
    }
    NSDictionary *meta = [json[@"metadata"] isKindOfClass:[NSDictionary class]] ? json[@"metadata"] : @{};
    NSString *src = meta[@"source"] ?: meta[@"provider"] ?: @"LyricsPlus (KPoe)";
    return [self finalize:lines synced:anyTimed source:src];
}

#pragma mark Provider: Radiant / Atomix

- (YLPResult *)fetchRadiant:(YLPSongInfo *)song fetchId:(NSInteger)fid {
    NSString *title = YLPTrim(song.title), *artist = YLPTrim(song.artist);
    if (!title.length || !artist.length) return nil;
    NSMutableArray<NSString *> *titles = [NSMutableArray arrayWithObject:title];
    NSString *stripped = YLPStripFeaturing(title);
    if (stripped.length && ![stripped isEqualToString:title]) [titles addObject:stripped];

    for (NSString *t in titles) {
        NSMutableString *q = [NSMutableString stringWithFormat:@"title=%@&artist=%@&platform=%@",
                              YLPURLEncode(t), YLPURLEncode(artist), YLPURLEncode(kRadiantPlatform)];
        if (song.isrc.length) [q appendFormat:@"&isrc=%@", YLPURLEncode(song.isrc)];
        for (NSDictionary *ep in RadiantEndpoints()) {
            if (![self stillCurrent:fid]) return nil;
            NSDictionary *headers = nil;
            if ([ep[@"auth"] boolValue]) {
                headers = @{ @"P-Access-Token-Id": kRadiantTokenId,
                             @"P-Access-Token":    kRadiantToken,
                             @"x-client-ip":       [self publicIp:fid] };
            }
            NSString *url = [NSString stringWithFormat:@"%@?%@", ep[@"url"], q];
            id d = [self getJSON:url headers:headers fetchId:fid];
            YLPResult *r = [self parseRadiant:d];
            if (r.lines.count) return r;
        }
    }
    return nil;
}

// Radiant returns { type:'Word'|'Line', data:[{ startTime(ms)|time, duration(ms), endTime, text }] }.
- (YLPResult *)parseRadiant:(id)json {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    NSString *type = json[@"type"];
    NSArray *data  = json[@"data"];
    if (![data isKindOfClass:[NSArray class]] || data.count == 0) return nil;
    if (!([type isEqualToString:@"Word"] || [type isEqualToString:@"Line"])) return nil;
    NSMutableArray<YLPLine *> *lines = [NSMutableArray array];
    BOOL anyTimed = NO;
    for (NSDictionary *i in data) {
        if (![i isKindOfClass:[NSDictionary class]]) continue;
        double stMs = [(i[@"startTime"] ?: i[@"time"] ?: @0) doubleValue];
        double st = stMs / 1000.0;
        NSString *text = [i[@"text"] isKindOfClass:[NSString class]] ? i[@"text"] : @"";
        if (st > 0) anyTimed = YES;
        YLPLine *line = [YLPLine new];
        line.startTime = st;
        line.isGap = YLPIsGapText(text);
        line.text  = line.isGap ? @"" : YLPTrim(text);
        if (!line.isGap) {
            // Keep the provider's FULL line text as the display text (never lose words)
            // and attach the syllables. YLPKaraokeLineView maps each syllable onto this
            // full text by alphanumeric matching, so partial or punctuation-divergent
            // syllabi still sweep what they can without dropping any words or the whole
            // line's word timing. (Previously a strict reconstruct-check set words=nil,
            // which silently disabled the sweep on most real songs.)
            line.words = YLPBuildSyllables(i[@"syllabus"], st, NULL);
        }
        [lines addObject:line];
    }
    NSDictionary *meta = [json[@"metadata"] isKindOfClass:[NSDictionary class]] ? json[@"metadata"] : @{};
    NSString *src = meta[@"source"] ? [NSString stringWithFormat:@"Radiant Lyrics / %@", meta[@"source"]] : @"Radiant Lyrics";
    return [self finalize:lines synced:anyTimed source:src];
}

#pragma mark Provider: LRCLIB

- (YLPResult *)fetchLRCLib:(YLPSongInfo *)song fetchId:(NSInteger)fid {
    YLPResult *exact = [self fetchLRCLibExact:song fetchId:fid];
    if (exact.lines.count) return exact;
    return [self fetchLRCLibSearch:song fetchId:fid];
}

- (YLPResult *)fetchLRCLibExact:(YLPSongInfo *)song fetchId:(NSInteger)fid {
    NSMutableString *q = [NSMutableString stringWithFormat:@"artist_name=%@&track_name=%@",
                          YLPURLEncode(song.artist ?: @""), YLPURLEncode(song.title ?: @"")];
    if (song.album.length) [q appendFormat:@"&album_name=%@", YLPURLEncode(song.album)];
    if (song.duration > 0) [q appendFormat:@"&duration=%ld", (long)llround(song.duration)];
    id d = [self getJSON:[NSString stringWithFormat:@"%@?%@", kLRCLibGet, q] headers:nil fetchId:fid];
    return [self parseLRCLib:d];
}

- (YLPResult *)fetchLRCLibSearch:(YLPSongInfo *)song fetchId:(NSInteger)fid {
    NSString *query = YLPTrim([NSString stringWithFormat:@"%@ %@", song.artist ?: @"", song.title ?: @""]);
    if (!query.length) return nil;
    NSString *url = [NSString stringWithFormat:@"%@?q=%@", kLRCLibSearch, YLPURLEncode(query)];
    id results = [self getJSON:url headers:nil fetchId:fid];
    if (![results isKindOfClass:[NSArray class]] || [results count] == 0) return nil;

    NSString *nt = YLPNormalizeForCompare(song.title), *na = YLPNormalizeForCompare(song.artist);
    NSDictionary *best = nil; NSInteger bestScore = NSIntegerMin;
    for (NSDictionary *item in results) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *it = YLPNormalizeForCompare(item[@"trackName"]);
        NSString *ia = YLPNormalizeForCompare(item[@"artistName"]);
        NSInteger s = 0;
        if ([item[@"syncedLyrics"] isKindOfClass:[NSString class]] && [item[@"syncedLyrics"] length]) s += 100;
        if ([it isEqualToString:nt]) s += 35;
        else if ([it containsString:nt] || [nt containsString:it]) s += 15;
        if ([ia isEqualToString:na]) s += 30;
        else if ([ia containsString:na] || [na containsString:ia]) s += 15;
        if (song.duration > 0 && item[@"duration"]) {
            double diff = fabs([item[@"duration"] doubleValue] - song.duration);
            if (diff <= 2) s += 25; else if (diff <= 5) s += 12;
        }
        if (s > bestScore) { bestScore = s; best = item; }
    }
    return [self parseLRCLib:best];
}

- (YLPResult *)parseLRCLib:(id)json {
    if (![json isKindOfClass:[NSDictionary class]]) return nil;
    NSDictionary *d = json;
    NSString *synced = [d[@"syncedLyrics"] isKindOfClass:[NSString class]] ? d[@"syncedLyrics"] : nil;
    if (synced.length) {
        YLPResult *r = [self parseLRC:synced source:@"LRCLIB" synced:YES];
        if (r.lines.count) return r;
    }
    NSString *plain = [d[@"plainLyrics"] isKindOfClass:[NSString class]] ? d[@"plainLyrics"] : nil;
    if (plain.length) {
        YLPResult *r = [self parseLRC:plain source:@"LRCLIB (Plain)" synced:NO];
        if (r.lines.count) return r;
        // plainLyrics has no timestamps; parseLRC returns nothing for it -> build unsynced lines directly.
        NSMutableArray<YLPLine *> *lines = [NSMutableArray array];
        for (NSString *raw in [plain componentsSeparatedByString:@"\n"]) {
            YLPLine *line = [YLPLine new];
            line.startTime = 0;
            line.isGap = YLPIsGapText(raw);
            line.text  = line.isGap ? @"" : YLPTrim(raw);
            [lines addObject:line];
        }
        return [self finalize:lines synced:NO source:@"LRCLIB (Plain)"];
    }
    return nil;
}

// LRC parser: [mm:ss.xx] / [mm:ss.xxx]. centiseconds vs ms decided by digit count.
- (YLPResult *)parseLRC:(NSString *)lrc source:(NSString *)source synced:(BOOL)synced {
    static NSRegularExpression *re = nil; static dispatch_once_t once;
    dispatch_once(&once, ^{
        re = [NSRegularExpression regularExpressionWithPattern:
              @"^\\[(\\d{1,3}):(\\d{2})(?:\\.(\\d{2,3}))?\\](.*)$" options:0 error:nil];
    });
    NSMutableArray<YLPLine *> *lines = [NSMutableArray array];
    for (NSString *raw in [lrc componentsSeparatedByString:@"\n"]) {
        NSString *t = YLPTrim(raw);
        if (!t.length) continue;
        NSTextCheckingResult *m = [re firstMatchInString:t options:0 range:NSMakeRange(0, t.length)];
        if (!m) continue;
        int mm = [[t substringWithRange:[m rangeAtIndex:1]] intValue];
        int ss = [[t substringWithRange:[m rangeAtIndex:2]] intValue];
        double frac = 0;
        if ([m rangeAtIndex:3].location != NSNotFound) {
            NSString *fs = [t substringWithRange:[m rangeAtIndex:3]];
            frac = [fs doubleValue] / (fs.length == 2 ? 100.0 : 1000.0);
        }
        NSString *text = [m rangeAtIndex:4].location != NSNotFound ? [t substringWithRange:[m rangeAtIndex:4]] : @"";
        YLPLine *line = [YLPLine new];
        line.startTime = mm * 60.0 + ss + frac;
        line.isGap = YLPIsGapText(text);
        line.text  = line.isGap ? @"" : YLPTrim(text);
        [lines addObject:line];
    }
    if (!lines.count) return nil;
    return [self finalize:lines synced:synced source:source];
}

#pragma mark Provider: KPoe catalog normalize (last resort)

- (YLPSongInfo *)searchKPoeCatalog:(YLPSongInfo *)song fetchId:(NSInteger)fid {
    NSString *query = YLPTrim([NSString stringWithFormat:@"%@ %@", song.title ?: @"", song.artist ?: @""]);
    if (!query.length) return nil;
    for (NSString *base in KPoeServers()) {
        if (![self stillCurrent:fid]) return nil;
        NSString *nb = [base hasSuffix:@"/"] ? [base substringToIndex:base.length-1] : base;
        NSString *url = [NSString stringWithFormat:@"%@/v1/songlist/search?q=%@", nb, YLPURLEncode(query)];
        id payload = [self getJSON:url headers:nil fetchId:fid];
        NSArray *results = nil;
        if ([payload isKindOfClass:[NSDictionary class]] && [payload[@"results"] isKindOfClass:[NSArray class]])
            results = payload[@"results"];
        else if ([payload isKindOfClass:[NSArray class]])
            results = payload;
        if (!results.count) continue;
        NSDictionary *chosen = nil;
        for (NSDictionary *item in results) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            if ([item[@"id"] isKindOfClass:[NSDictionary class]] && item[@"id"][@"appleMusic"]) { chosen = item; break; }
            if (!chosen) chosen = item;
        }
        if (chosen[@"title"] && chosen[@"artist"]) {
            YLPSongInfo *out = [YLPSongInfo new];
            out.title    = chosen[@"title"];
            out.artist   = chosen[@"artist"];
            out.album    = chosen[@"album"] ?: song.album;
            out.duration = chosen[@"durationMs"] ? llround([chosen[@"durationMs"] doubleValue] / 1000.0) : song.duration;
            out.isrc     = chosen[@"isrc"] ?: song.isrc;
            return out;
        }
    }
    return nil;
}

#pragma mark finalize: sort, fill endTimes (native ignores, but keep ordering), drop gaps

- (YLPResult *)finalize:(NSMutableArray<YLPLine *> *)lines synced:(BOOL)synced source:(NSString *)source {
    if (!lines.count) return nil;
    if (synced) {
        [lines sortUsingComparator:^NSComparisonResult(YLPLine *a, YLPLine *b) {
            if (a.startTime < b.startTime) return NSOrderedAscending;
            if (a.startTime > b.startTime) return NSOrderedDescending;
            return NSOrderedSame;
        }];
    }
    // Drop gap-only lines for the native line-only renderer (blank lines look broken).
    NSMutableArray<YLPLine *> *kept = [NSMutableArray array];
    for (YLPLine *l in lines) if (!l.isGap && l.text.length) [kept addObject:l];
    if (!kept.count) return nil;

    YLPResult *r = [YLPResult new];
    r.lines    = kept;
    r.syncType = synced ? YLPSyncTypeSynced : YLPSyncTypeUnsynced;
    r.source   = source ?: @"Unknown";
    return r;
}

#pragma mark orchestrator (auto waterfall)

- (void)fetchForSong:(YLPSongInfo *)song fetchId:(NSInteger)fid completion:(YLPFetchCompletion)completion {
    NSString *pref = self.preferredSource;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        YLPResult *r = nil;
        @try {
            if ([pref isEqualToString:@"kpoe"]) {
                r = [self fetchKPoe:song fetchId:fid];
                if (!r) r = [self fetchRadiant:song fetchId:fid];
                if (!r) r = [self fetchLRCLib:song fetchId:fid];
            } else if ([pref isEqualToString:@"radiant"]) {
                r = [self fetchRadiant:song fetchId:fid];
                if (!r) r = [self fetchKPoe:song fetchId:fid];
                if (!r) r = [self fetchLRCLib:song fetchId:fid];
            } else if ([pref isEqualToString:@"lrclib"]) {
                r = [self fetchLRCLib:song fetchId:fid];
                if (!r) r = [self fetchKPoe:song fetchId:fid];
                if (!r) r = [self fetchRadiant:song fetchId:fid];
            } else { // "auto" — userscript default order
                r = [self fetchKPoe:song fetchId:fid];
                if (!r) r = [self fetchRadiant:song fetchId:fid];
                if (!r) r = [self fetchLRCLib:song fetchId:fid];
            }
            // Last-resort catalog normalize -> retry KPoe (skip when lrclib-only chosen).
            if (!r && ![pref isEqualToString:@"lrclib"]) {
                YLPSongInfo *norm = [self searchKPoeCatalog:song fetchId:fid];
                if (norm) r = [self fetchKPoe:norm fetchId:fid];
            }
        } @catch (NSException *e) {
            NSLog(@"[YouLy+] fetch exception: %@", e);
            r = nil;
        }
        BOOL current = [self stillCurrent:fid];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!current) return;   // a newer track started; drop this result (abort-on-change)
            completion(r);
        });
    });
}

@end
