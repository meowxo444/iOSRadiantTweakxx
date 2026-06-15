// YLPSafe.h — crash-safe raw-offset memory access for Swift-class ivars.
//
// PROBLEM: TIDAL's LyricsScene / PlayerScene / cell classes are Swift classes
// (_TtC...). Swift stored properties are NOT exposed as Objective-C ivars, so
// class_getInstanceVariable() always returns NULL and we must fall back to
// hardcoded byte offsets. If the offset doesn't match the running build, reading
// it yields a garbage pointer, and calling [garbage isKindOfClass:] (or
// swift_release on garbage) crashes with EXC_BAD_ACCESS.
//
// SOLUTION: validate every pointer with malloc_size() BEFORE dereferencing it.
// malloc_size() consults the malloc zone's page metadata — it does NOT
// dereference the pointer — so it is crash-safe even for garbage addresses.
// A UIKit object (UIView, UILabel, UICollectionView, UIButton) is always a
// heap allocation, so malloc_size > 0 confirms it. A garbage value from a wrong
// offset returns 0 → we treat it as nil (feature degrades gracefully, no crash).
//
// For collectionView and cell label, we additionally search the view hierarchy
// as a version-independent fallback that needs no offset at all.

#ifndef YLP_SAFE_H
#define YLP_SAFE_H

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <malloc/malloc.h>

// -----------------------------------------------------------------------
// Pointer validation
// -----------------------------------------------------------------------

/// Returns YES if `ptr` is a valid heap object (safe to send ObjC messages to).
/// Crash-safe: never dereferences the pointer. malloc_size() looks up the
/// malloc zone metadata. UIKit objects (UIView/UILabel/UICollectionView/UIButton)
/// are always real heap allocations, so malloc_size > 0 confirms validity.
/// A garbage value from a wrong offset returns 0 → treated as invalid.
NS_INLINE BOOL YLPIsHeapObject(id ptr) {
    if (!ptr) return NO;
    return malloc_size((__bridge const void *)ptr) > 0;
}

// -----------------------------------------------------------------------
// Safe object-ivar read (validates result before returning)
// -----------------------------------------------------------------------

/// Read an object ivar. Tries the runtime name first (correct when available),
/// then the hardcoded fallback offset, then VALIDATES the result with malloc_size.
/// Returns nil if the offset produced garbage (wrong build), preventing a crash.
NS_INLINE id YLPSafeIvarObject(id obj, const char *name, ptrdiff_t fallback) {
    if (!obj) return nil;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    if (iv) return object_getIvar(obj, iv);          // runtime-safe path
    // Fallback: raw byte offset (Swift property, no ObjC ivar).
    if (fallback <= 0) return nil;
    void *raw = (__bridge void *)obj;
    id value = (__bridge id)(*(void **)((uint8_t *)raw + fallback));
    if (value && !YLPIsHeapObject(value)) return nil; // garbage from wrong offset
    return value;
}

/// Read a primitive ivar (NSInteger/Int32/etc.) safely. Validates that the
/// offset is within the object's malloc allocation before reading, so a wrong
/// offset can't read past the allocation boundary (segfault).
NS_INLINE BOOL YLPSafeReadPrimitive(id obj, ptrdiff_t fallback, void *out, size_t outSize) {
    if (!obj) return NO;
    void *raw = (__bridge void *)obj;
    // Resolve by runtime name "focusedPosition" if available:
    // (handled by caller; here we just do the validated raw read)
    size_t allocSize = malloc_size(raw);
    if (allocSize > 0 && (size_t)(fallback + (ptrdiff_t)outSize) > allocSize) return NO;
    memcpy(out, (uint8_t *)raw + fallback, outSize);
    return YES;
}

// -----------------------------------------------------------------------
// View-hierarchy search (version-independent, no offsets needed)
// -----------------------------------------------------------------------

/// Recursively find the first UICollectionView in a view hierarchy.
NS_INLINE UICollectionView *YLPFindCollectionViewInViews(UIView *view) {
    if (!view) return nil;
    if ([view isKindOfClass:[UICollectionView class]])
        return (UICollectionView *)view;
    // NOTE: must copy subviews because the array can mutate during recursion
    // (layout passes can add/remove views).
    NSArray<UIView *> *subs = [view.subviews copy];
    for (UIView *sub in subs) {
        UICollectionView *cv = YLPFindCollectionViewInViews(sub);
        if (cv) return cv;
    }
    return nil;
}

/// Find the LyricsScene's collection view: runtime ivar → validated offset →
/// view-hierarchy search. Version-independent and crash-free.
NS_INLINE UICollectionView *YLPFindCollectionView(UIViewController *scene) {
    if (!scene) return nil;
    // 1) Runtime ivar (works if the property is @objc).
    Ivar iv = class_getInstanceVariable(object_getClass(scene), "collectionView");
    if (iv) {
        id cv = object_getIvar(scene, iv);
        if ([cv isKindOfClass:[UICollectionView class]]) return cv;
    }
    // 2) Hardcoded offset + validation.
    UICollectionView *cv = (UICollectionView *)YLPSafeIvarObject(scene, "_cv", 0xd8);
    if ([cv isKindOfClass:[UICollectionView class]]) return cv;
    // 3) View-hierarchy search (version-independent fallback).
    if (scene.isViewLoaded) {
        UICollectionView *found = YLPFindCollectionViewInViews(scene.view);
        if (found) return found;
    }
    return nil;
}

/// Find the lyric-line label inside a collection-view cell. Tries runtime ivar,
/// then validates the offset, then searches contentView subviews.
NS_INLINE UILabel *YLPFindCellLabel(UICollectionViewCell *cell) {
    if (!cell) return nil;
    // 1) Runtime ivar.
    Ivar iv = class_getInstanceVariable(object_getClass(cell), "label");
    if (iv) {
        id lbl = object_getIvar(cell, iv);
        if ([lbl isKindOfClass:[UILabel class]]) return lbl;
    }
    // 2) Hardcoded offset + validation.
    UILabel *lbl = (UILabel *)YLPSafeIvarObject(cell, "_lbl", 0x8);
    if ([lbl isKindOfClass:[UILabel class]]) return lbl;
    // 3) View-hierarchy search: find the largest UILabel in contentView
    //    (the lyric line is the cell's primary text).
    UILabel *best = nil;
    CGFloat bestArea = 0;
    for (UIView *sub in cell.contentView.subviews) {
        if ([sub isKindOfClass:[UILabel class]]) {
            UILabel *l = (UILabel *)sub;
            CGFloat area = l.frame.size.width * l.frame.size.height;
            if (area >= bestArea) { bestArea = area; best = l; }
        }
    }
    return best;
}

#endif /* YLP_SAFE_H */
