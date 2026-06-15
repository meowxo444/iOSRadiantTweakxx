// YLPSubtitleBridge.swift  (stdlib-only edition, crash-hardened)
//
// The single piece that MUST be Swift: TIDAL's lyric line model
//   struct LyricsSubtitle { duration: Double /* seconds */; text: String }
// is a Swift value type that is NOT exposed to the Objective-C runtime, so a
// real `[LyricsSubtitle]` can only be built from Swift.
//
// `YLPSubtitle` is declared with the identical stored-property layout
// (8-byte Double, then 16-byte Swift String). Under Swift 5's stable ABI
// (iOS 15+, which this binary targets) `[YLPSubtitle]` is bit-compatible with
// `[LyricsSubtitle]`: the native collection-view code reads `arr[i].duration`
// and `arr[i].text` and gets exactly our values.
//
// CRASH-SAFETY: The LyricsScene is a Swift class (_TtC4WiMP11LyricsScene). Its
// stored properties (lyricsSubtitleArray, etc.) are NOT exposed as ObjC ivars,
// so class_getInstanceVariable returns NULL and we fall back to hardcoded byte
// offsets. If those offsets don't match the running TIDAL build, the "old value"
// at the offset is garbage. Writing via `slot.pointee = arr` would ARC-release
// that garbage → EXC_BAD_ACCESS crash. To prevent this, we VALIDATE the old
// value before any release: it must be zero (uninitialised), the empty-array
// singleton, or a heap object (malloc_size > 0). Anything else → skip the write
// (graceful degradation, no crash).
//
// IMPORTANT: this file imports NOTHING beyond the implicit Swift standard
// library (Foundation/UIKit/Dispatch can't be cross-compiled from Linux). UIKit
// work (reloadData/layout) is delegated to ylp_refresh_collection_view() in
// YLPRefresh.m via @_silgen_name. objc-runtime C functions are declared via
// @_silgen_name and resolve against libobjc at link time.

// ----------------------------------------------------------------
// C bridging declarations (stdlib-only: no imports)
// ----------------------------------------------------------------

@_silgen_name("objc_getClass")
private func _objc_getClass(_ name: UnsafePointer<CChar>) -> OpaquePointer?

@_silgen_name("class_getInstanceVariable")
private func _class_getInstanceVariable(_ cls: OpaquePointer, _ name: UnsafePointer<CChar>) -> OpaquePointer?

@_silgen_name("ivar_getOffset")
private func _ivar_getOffset(_ ivar: OpaquePointer) -> Int

@_silgen_name("malloc_size")
private func _malloc_size(_ ptr: UnsafeRawPointer?) -> Int

// Delegated UIKit work (reloadData / invalidateLayout / layoutIfNeeded, main-thread safe).
@_silgen_name("ylp_refresh_collection_view")
private func _ylp_refresh_collection_view(_ collectionViewPtr: UnsafeMutableRawPointer?)

// ----------------------------------------------------------------
// Layout-identical mirror of TIDAL's LyricsSubtitle.
// ----------------------------------------------------------------

struct YLPSubtitle {
    var duration: Double   // line start time, in SECONDS (native field is literally named `duration`)
    var text: String
}

// ---- ivar offsets, resolved once from the runtime (fallbacks = verified 7555) ----
private var offSubtitleArray: Int  = 0x130
private var offLyricsMode: Int     = 0x122
private var offIsRTL: Int          = 0x121
private var offCollectionView: Int = 0xd8
private var offsetsResolved = false

/// The first machine word of an empty [YLPSubtitle]. Swift empty arrays all
/// share a single immortal singleton storage object. We capture its address
/// once so we can recognise it when validating the existing ivar value: if the
/// current value equals this, it's the empty singleton and releasing it is a
/// no-op (safe). If it's anything else and not a heap object, it's garbage from
/// a wrong offset → skip the write to avoid crashing.
private let kEmptyArrayWord: UInt = {
    var empty = [YLPSubtitle]()
    return withUnsafePointer(to: &empty) { p -> UInt in
        return UnsafeRawPointer(p).load(as: UInt.self)
    }
}()

private func ivarOffset(_ cls: OpaquePointer, _ name: String, _ fallback: Int) -> Int {
    return name.withCString { cName -> Int in
        if let iv = _class_getInstanceVariable(cls, cName) {
            return _ivar_getOffset(iv)
        }
        return fallback
    }
}

private func resolveOffsets() {
    if offsetsResolved { return }
    offsetsResolved = true
    guard let cls = "_TtC4WiMP11LyricsScene".withCString({ _objc_getClass($0) }) else { return }
    offSubtitleArray  = ivarOffset(cls, "lyricsSubtitleArray", 0x130)
    offLyricsMode     = ivarOffset(cls, "lyricsMode",          0x122)
    offIsRTL          = ivarOffset(cls, "isRightToLeft",       0x121)
    offCollectionView = ivarOffset(cls, "collectionView",      0xd8)
}

/// Validate that the word at an ivar offset looks like a plausible Swift array
/// storage pointer. Returns true for: zero (uninitialised), the empty-array
/// singleton, or a heap object. Returns false for garbage (wrong offset).
private func isValidArrayWord(_ word: UInt) -> Bool {
    if word == 0 { return true }                         // uninitialised ivar
    if word == kEmptyArrayWord { return true }           // empty singleton (immortal)
    if let ptr = UnsafeRawPointer(bitPattern: word) {
        return _malloc_size(ptr) > 0                     // heap-allocated array storage
    }
    return false
}

// ----------------------------------------------------------------
// Public C entry points (declared in YLPBridge.h as @_cdecl).
// ----------------------------------------------------------------

/// Build a real `[LyricsSubtitle]` from parallel C arrays and write it into the
/// scene's ivars, then reloadData. Returns the number of lines written.
/// Returns 0 (and skips the write) if the ivar offset appears wrong for this
/// build — this prevents the EXC_BAD_ACCESS crash that occurred when the
/// hardcoded offset didn't match.
@_cdecl("ylp_apply_lyrics")
public func ylp_apply_lyrics(_ scenePtr: UnsafeMutableRawPointer,
                             _ times: UnsafePointer<Double>,
                             _ texts: UnsafePointer<UnsafePointer<CChar>?>,
                             _ count: Int32,
                             _ timeSynced: Int32,
                             _ rtl: Int32) -> Int32 {
    resolveOffsets()
    let n = Int(count)
    guard n > 0 else { return 0 }

    // 1) Build the bit-compatible array.
    var arr = [YLPSubtitle]()
    arr.reserveCapacity(n)
    for i in 0..<n {
        let t: String = (texts[i] != nil) ? String(cString: texts[i]!) : ""
        arr.append(YLPSubtitle(duration: times[i], text: t))
    }

    let b = scenePtr

    // 2) Validate the existing value before writing. If the offset is wrong for
    //    this build, the old value is garbage and ARC-releasing it would crash.
    let raw = b.advanced(by: offSubtitleArray)
    let word = raw.load(as: UInt.self)
    guard isValidArrayWord(word) else {
        // The offset doesn't point to a valid Swift array for this build.
        // Skip the write entirely — no crash, feature degrades gracefully.
        return 0
    }
    let slot = raw.bindMemory(to: [YLPSubtitle].self, capacity: 1)
    if word == 0 {
        slot.initialize(to: arr)              // uninitialised ivar: retain new only
    } else {
        slot.pointee = arr                    // valid old array: release-old + retain-new
    }

    // 3) lyricsMode: 0 = timeSynced, 1 = manual  (1-byte enum)
    b.advanced(by: offLyricsMode).storeBytes(of: (timeSynced != 0) ? 0 : 1, as: UInt8.self)
    // 4) isRightToLeft (1-byte bool)
    b.advanced(by: offIsRTL).storeBytes(of: (rtl != 0) ? 1 : 0, as: UInt8.self)

    // 5) reloadData on the collection view (validated + delegated to ObjC helper).
    let cvWord = b.advanced(by: offCollectionView).load(as: UInt.self)
    if cvWord != 0,
       let cvPtr = UnsafeRawPointer(bitPattern: cvWord),
       _malloc_size(cvPtr) > 0,
       let cvMutable = UnsafeMutableRawPointer(bitPattern: cvWord) {
        _ylp_refresh_collection_view(cvMutable)
    }
    return Int32(n)
}

/// Best-effort count of the scene's current lyricsSubtitleArray ivar, so the ObjC
/// side can avoid overwriting real native lyrics. Returns 0 if the offset is
/// wrong for this build (garbage value detected).
@_cdecl("ylp_native_line_count")
public func ylp_native_line_count(_ scenePtr: UnsafeMutableRawPointer) -> Int32 {
    resolveOffsets()
    let raw = scenePtr.advanced(by: offSubtitleArray)
    let word = raw.load(as: UInt.self)
    if word == 0 || word == kEmptyArrayWord { return 0 }
    guard isValidArrayWord(word) else { return 0 }  // garbage → treat as empty
    let slot = raw.bindMemory(to: [YLPSubtitle].self, capacity: 1)
    return Int32(slot.pointee.count)
}

/// Clear the scene's lyricsSubtitleArray and reset lyricsMode to manual, then
/// reloadData. Returns 1 on success, 0 if the offset appears wrong (skipped to
/// avoid crashing).
@_cdecl("ylp_clear_lyrics")
public func ylp_clear_lyrics(_ scenePtr: UnsafeMutableRawPointer) -> Int32 {
    resolveOffsets()
    let b = scenePtr

    // 1) Validate before clearing. If the offset is wrong, there's nothing valid
    //    to clear — skip to avoid corrupting the wrong memory.
    let raw = b.advanced(by: offSubtitleArray)
    let word = raw.load(as: UInt.self)
    guard isValidArrayWord(word) else { return 0 }
    if word != 0 {
        let slot = raw.bindMemory(to: [YLPSubtitle].self, capacity: 1)
        slot.pointee = []           // safe: destroys old, stores empty
    } else {
        let slot = raw.bindMemory(to: [YLPSubtitle].self, capacity: 1)
        slot.initialize(to: [])     // first-time init
    }

    // 2) lyricsMode -> manual (1)
    b.advanced(by: offLyricsMode).storeBytes(of: UInt8(1), as: UInt8.self)
    // 3) isRightToLeft -> NO
    b.advanced(by: offIsRTL).storeBytes(of: UInt8(0), as: UInt8.self)

    // 4) reloadData (validated + delegated).
    let cvWord = b.advanced(by: offCollectionView).load(as: UInt.self)
    if cvWord != 0,
       let cvPtr = UnsafeRawPointer(bitPattern: cvWord),
       _malloc_size(cvPtr) > 0,
       let cvMutable = UnsafeMutableRawPointer(bitPattern: cvWord) {
        _ylp_refresh_collection_view(cvMutable)
    }
    return 1
}
