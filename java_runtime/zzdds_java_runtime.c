/* Hand-written native implementation of io.zzdds.runtime.ZzddsRuntime — see
 * that class's javadoc for the contract. The zzdds plugin
 * generates the typed <Topic>TypeSupport/DataWriter/DataReader wrappers that
 * call into this fixed surface (see tools/zidl_plugin/java.zig).
 * Compiled into libzzdds_jni.so alongside the generated entity
 * JNI bridge (dcps_jni.c) — see build.zig's -Djava-binding=true section.
 */
#include <jni.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "dcps.h"
#include "zzdds_c.h"

/* GetFieldID fails (leaving a pending NoSuchFieldError) for any object
 * whose class has no `ptr_` field at all -- e.g. a caller passing some
 * unrelated Java object where a zzdds entity wrapper was expected. Calling
 * GetLongField with the resulting invalid field ID is itself undefined
 * behavior, not just "reads garbage": a second, distinct crash this
 * function must not let through regardless of which caller reaches it,
 * including the handful of deliberately null-tolerant callers below (a
 * non-null-but-wrong-type argument needs the same protection they already
 * give a null one). Clears the pending exception and returns NULL rather
 * than letting NoSuchFieldError leak out as this function's own contract --
 * callers that want a clear Java-level exception for their own caller go
 * through zzdds_java_require_unboxed below instead, which re-raises
 * IllegalArgumentException. Found via Greptile PR #67 review, second round
 * ("an object that is not a live base factory wrapper"). */
static void *zzdds_java_unbox(JNIEnv *env, jobject obj) {
    if (obj == NULL) return NULL;
    jclass cls = (*env)->GetObjectClass(env, obj);
    jfieldID fid = (*env)->GetFieldID(env, cls, "ptr_", "J");
    if (fid == NULL) {
        (*env)->ExceptionClear(env);
        return NULL;
    }
    return (void *)(intptr_t)(*env)->GetLongField(env, obj, fid);
}

/* ── JNI boundary hardening ───────────────────────────────────────────────
 *
 * zzdds_java_unbox(env, NULL) returns a native NULL rather than crashing --
 * but nearly every zzdds C-ABI function this file forwards an unboxed
 * handle into declares its parameter as a non-nullable `*anyopaque`/
 * `[*:0]const u8` and dereferences it unconditionally (entity-box vtable
 * dispatch, std.mem.span on a string), so a Java caller passing an
 * explicit `null` for one of ZzddsRuntime's `static native` handle/string
 * parameters (unlike an instance-method receiver, the JVM does not
 * null-check these on its own) still reached a native crash that took the
 * whole JVM down instead of a catchable Java exception. Found via Greptile
 * PR #67 review flagging it on the two new functions added there
 * (configureFromFile/asZzddsFactory), then generalized here to every call
 * site in this file with the same risk profile -- see CHANGELOG.md
 * (2026-08-20) for the full audit. Deliberately NOT applied to the
 * handful of call sites where null already has real, documented meaning:
 * cftMatchSample's cft==NULL "no filter" convention, and
 * zzdds_java_waitset_attach_condition's explicit cond==NULL pass-through.
 */

/* Throws java.lang.NullPointerException naming `param_name` and returns
 * false if `obj` is null; true (nothing thrown) otherwise. Callers must
 * check the return and bail out immediately -- returning whatever their
 * own JNI return type's "nothing happened" sentinel is (NULL/0/JNI_FALSE)
 * -- leaving the exception to propagate back to the Java caller instead of
 * proceeding into a native call that would dereference the null handle. */
static bool zzdds_java_require_non_null(JNIEnv *env, jobject obj, const char *param_name) {
    if (obj != NULL) return true;
    jclass npe = (*env)->FindClass(env, "java/lang/NullPointerException");
    if (npe != NULL) (*env)->ThrowNew(env, npe, param_name);
    return false;
}

/* zidl's generated JNI bridge (dcps_jni.c, linked into this library) converts
 * strings between Java and standard UTF-8, what the C API takes and returns.
 * JNI's own GetStringUTFChars/NewStringUTF use modified UTF-8, which differs
 * for characters above U+FFFF. Each returns NULL for a NULL argument, or with
 * an exception pending on failure; zidl_java_to_utf8's result is freed with
 * free(). These prototypes must match zidl's definitions. */
extern char *zidl_java_to_utf8(JNIEnv *env, jstring s, void *(*alloc)(size_t));
extern jstring zidl_java_from_utf8(JNIEnv *env, const char *s);

/* Same null-guard as zzdds_java_require_non_null, plus converts `str` to a
 * NUL-terminated UTF-8 C string (free() it) for the C-ABI functions in this
 * file that take a non-nullable `const char *`/`[*:0]const u8` path/name
 * parameter. Returns NULL -- with a pending Java exception, either the
 * NullPointerException thrown here or the OutOfMemoryError of a failed
 * conversion -- on either failure; callers must check for NULL and bail out. */
static char *zzdds_java_require_utf8(JNIEnv *env, jstring str, const char *param_name) {
    if (!zzdds_java_require_non_null(env, (jobject)str, param_name)) return NULL;
    return zidl_java_to_utf8(env, str, malloc);
}

/* Combines zzdds_java_require_non_null with zzdds_java_unbox: throws
 * NullPointerException for a null `obj` (as before), or
 * IllegalArgumentException for a non-null `obj` that isn't a real zzdds
 * entity wrapper (zzdds_java_unbox's own GetFieldID guard already turns
 * that case into a NULL return instead of a crash -- this just gives it a
 * clear, named Java-level exception too, instead of silently returning
 * NULL the way the deliberately null-tolerant callers below want). Every
 * "required" call site in this file that used to pair
 * zzdds_java_require_non_null with a raw zzdds_java_unbox call goes
 * through this instead. Does NOT verify `obj` is the *specific* wrapper
 * type a given call site expects (e.g. that a `factory` argument is really
 * a DomainParticipantFactoryImpl and not some other entity's wrapper,
 * which happens to share the same `ptr_` field shape) -- asZzddsFactory/
 * asZzddsDataWriter add an explicit IsInstanceOf check of their own for
 * that narrower case; see their own comments. */
static void *zzdds_java_require_unboxed(JNIEnv *env, jobject obj, const char *param_name) {
    if (!zzdds_java_require_non_null(env, obj, param_name)) return NULL;
    void *p = zzdds_java_unbox(env, obj);
    if (p == NULL) {
        jclass iae = (*env)->FindClass(env, "java/lang/IllegalArgumentException");
        if (iae != NULL) (*env)->ThrowNew(env, iae, param_name);
    }
    return p;
}

/* ── Lazily-cached (jclass, "(J)V" ctor jmethodID) pairs ─────────────────
 *
 * asZzddsFactory()/asZzddsDataWriter() each resolve their target class once
 * and cache it in a `static` local for subsequent calls. Without
 * synchronization, two threads racing on the *first* call can interleave:
 * one observes the other's non-NULL `cls` (a plain store, visible as soon
 * as it happens to land in this thread's view of memory — nothing enforces
 * an ordering) before that thread has finished writing `ctor`, and calls
 * NewObject with a NULL/stale method ID — a JNI fatal error or crash. One
 * shared mutex serializes both the first-time init and every subsequent
 * read of the pair, so a fully-initialized cache is always observed as a
 * whole. */
typedef struct {
    jclass cls;
    jmethodID ctor;
} zzdds_java_class_cache;

static pthread_mutex_t zzdds_java_class_cache_mu = PTHREAD_MUTEX_INITIALIZER;

/* Resolves `class_name`'s (jclass, "(J)V" constructor) pair into `*cache`,
 * caching it globally after the first successful call. Returns false
 * (leaving `*cache` untouched, so a later call retries from scratch) if
 * FindClass, NewGlobalRef, or GetMethodID fails — a Java exception is left
 * pending in each case; callers return NULL and let it propagate rather
 * than passing a null jclass/jmethodID into NewObject. Safe to call
 * concurrently from multiple threads. */
static bool zzdds_java_get_or_cache_class(JNIEnv *env, zzdds_java_class_cache *cache, const char *class_name) {
    pthread_mutex_lock(&zzdds_java_class_cache_mu);
    if (cache->cls == NULL) {
        jclass local = (*env)->FindClass(env, class_name);
        if (local == NULL) {
            pthread_mutex_unlock(&zzdds_java_class_cache_mu);
            return false;
        }
        jclass global = (jclass)(*env)->NewGlobalRef(env, local);
        (*env)->DeleteLocalRef(env, local);
        if (global == NULL) {
            pthread_mutex_unlock(&zzdds_java_class_cache_mu);
            return false;
        }
        jmethodID ctor = (*env)->GetMethodID(env, global, "<init>", "(J)V");
        if (ctor == NULL) {
            (*env)->DeleteGlobalRef(env, global);
            pthread_mutex_unlock(&zzdds_java_class_cache_mu);
            return false;
        }
        cache->ctor = ctor;
        cache->cls = global;
    }
    pthread_mutex_unlock(&zzdds_java_class_cache_mu);
    return true;
}

/* Narrower still than zzdds_java_require_unboxed: verifies `obj` (already
 * known non-null) is genuinely an instance of `class_name`, not just *some*
 * object with a `ptr_` field of the right shape. Every zzdds entity wrapper
 * class shares that same `private final long ptr_` field declaration, so a
 * caller passing the wrong entity's wrapper (e.g. a DataReaderImpl where
 * asZzddsDataWriter expects a DataWriter) would unbox "successfully" into
 * that entity's real native pointer, just of the wrong type -- the exact
 * type-confusion zzdds_java_unbox's own GetFieldID guard can't catch on its
 * own, since it has no way to know which entity type a given call site
 * actually wants. Needed specifically by the two extension-view "narrowing"
 * functions below, which take a plain `Object` (see their own javadoc for
 * why) and feed it straight into a native downcast that assumes the right
 * concrete type.
 *
 * Deliberately checks the concrete *Impl class (e.g.
 * io/zzdds/dcps/DomainParticipantFactoryImpl), not the public
 * Dcps.DDS.DomainParticipantFactory interface it implements: the interface
 * is implementable by any application class, which could set an arbitrary
 * `ptr_`-shaped field of its own and pass an IsInstanceOf-against-the-
 * interface check while still not being one of this binding's own boxed
 * handles. Checking the concrete class rules that out. It does NOT (and
 * structurally cannot, short of a live-handle registry this project has
 * nowhere else either) catch a *stale* handle -- a real, correctly-typed
 * wrapper whose underlying native entity has since been destroyed; see
 * docs/roadmap.md's "Bindings" gap ("JNI: no stale-handle detection").
 *
 * Reuses zzdds_java_class_cache/zzdds_java_get_or_cache_class (both just
 * above) rather than a standalone `static jclass` -- concrete classes have
 * the `(J)V` constructor that mechanism needs, and its existing mutex is
 * exactly the synchronized publication a bare, lock-free `static jclass`
 * here would be missing (Greptile PR #67 review flagged both this and the
 * interface-vs-concrete-class gap, in successive rounds). Throws
 * IllegalArgumentException naming `param_name` and returns false on any
 * failure (class resolution or the instance check itself). */
static bool zzdds_java_require_instance_of(JNIEnv *env, jobject obj, zzdds_java_class_cache *cache, const char *class_name, const char *param_name) {
    if (zzdds_java_get_or_cache_class(env, cache, class_name) && (*env)->IsInstanceOf(env, obj, cache->cls)) return true;
    jclass iae = (*env)->FindClass(env, "java/lang/IllegalArgumentException");
    if (iae != NULL) (*env)->ThrowNew(env, iae, param_name);
    return false;
}

/* Same as zzdds_java_require_instance_of, but accepts `obj` if it matches
 * ANY of `n` candidate concrete classes -- needed where a single JNI
 * parameter legitimately accepts more than one concrete entity type.
 * take_w_condition/take_next_instance_w_condition's `condition` argument is
 * the one case of this in the file: per the OMG spec it accepts either a
 * plain ReadCondition or its QueryCondition subtype, and — unlike the
 * interface hierarchy (QueryCondition extends ReadCondition) — the two
 * zzdds Impl classes are independent siblings, neither a Java subclass of
 * the other, so a single zzdds_java_require_instance_of check against
 * either one alone would wrongly reject the other. `caches`/`class_names`
 * are parallel arrays of length `n`. */
static bool zzdds_java_require_instance_of_any(JNIEnv *env, jobject obj, zzdds_java_class_cache *caches, const char *const *class_names, size_t n, const char *param_name) {
    for (size_t i = 0; i < n; i++) {
        if (zzdds_java_get_or_cache_class(env, &caches[i], class_names[i]) && (*env)->IsInstanceOf(env, obj, caches[i].cls)) return true;
    }
    jclass iae = (*env)->FindClass(env, "java/lang/IllegalArgumentException");
    if (iae != NULL) (*env)->ThrowNew(env, iae, param_name);
    return false;
}

/* ── WaitSet condition-attachment keepalive ──────────────────────────────
 *
 * Mirrors zzdds_cpp.hpp's WaitSetSupport::attach_condition -- see that
 * class's own doc comment for the full "why" (WaitSet attachment is not
 * ownership per spec, but a caller who drops their only Java reference to
 * an attached condition right after attaching would otherwise be left
 * holding a dangling wrapper the moment the underlying C-ABI entity is torn
 * down). Java has no equivalent of C++'s virtual-dispatch override (there is
 * no --java-impl-override, and WaitSetImpl.java is plain generated code) --
 * so instead of a subclass, this hooks in via JNI's RegisterNatives,
 * overriding WaitSetImpl's own generated n_attach_condition native binding
 * with the implementation below. Completely transparent to callers:
 * WaitSetImpl.java's public attach_condition()/detach_condition() methods
 * are unchanged, only which native implementation backs the private
 * n_attach_condition dispatch point changes. detach_condition needs no
 * override: the plain, inherited n_detach_condition already fires the same
 * release_fn, since it's the same underlying C-ABI attachment record either
 * way -- see zzdds_waitset_attach_condition_with_release's own doc comment
 * in zzdds_c.h.
 *
 * An earlier revision of this section pre-checked "is this condition
 * already attached" against a JNI-side list of its own before deciding
 * whether to register a release hook, and (once that check itself was made
 * atomic) also tried overriding n_detach_condition to keep that list in
 * sync. Both were the wrong tool: no ordering of a caller-side cache check
 * against a concurrent attach/detach on another thread can ever be made
 * airtight, because the cache and the real Zig-side attachment state are
 * protected by two different locks that are never held together (Greptile's
 * PR #62 review re-discovered a new variant of this three times running).
 * Fixed at the root instead: zzdds_waitset_attach_condition_with_release's
 * out_accepted parameter now reports, atomically under the Zig side's own
 * internal lock, whether THIS call's own release_ctx actually got stored
 * (true) or discarded as a duplicate (false) -- always attempt the real
 * registration and trust that answer, never guess first. And each
 * registration's ctx now owns its own JNI global ref directly (no shared
 * list at all), so release_trampoline never needs to look anything up by a
 * (waitset, handle) key that a concurrent reattach could have already
 * reused for a brand new, unrelated registration.
 */

/* zidl's generated dcps_jni.c (compiled into this same libzzdds_jni.so)
 * already captures the JavaVM* in JNI_OnLoad -- see this file's own later
 * zzdds_java_get_env() wrapper (TypeSupport section, below) for the fuller
 * comment on why this is declared here rather than defined twice. Declared
 * directly (not via that wrapper) because it's needed before that section
 * of the file is reached. */
extern JNIEnv *zidl_java_get_env(void);

typedef struct {
    /* Always a real, non-NULL global ref by the time a ctx reaches either
     * this trampoline or attach_condition's own cleanup path below --
     * zzdds_java_waitset_attach_condition never lets a ctx with a failed
     * NewGlobalRef proceed any further (see its own doc comment). */
    jobject global_ref;
} zzdds_java_waitset_release_ctx;

/* Fires from inside zzdds, outside any zzdds-internal lock, on whichever of
 * the three ways an attachment ends -- never synchronously from within
 * zzdds_java_waitset_attach_condition itself for an ACCEPTED registration
 * (only detach/destroy paths fire it for those); it CAN fire synchronously,
 * inline, when the registration attempt was a discarded duplicate -- see
 * zzdds_java_waitset_attach_condition's own handling of that case, which
 * frees ctx directly instead of going through this trampoline at all, so
 * this function only ever runs for a genuinely accepted registration. */
static void zzdds_java_waitset_release_trampoline(void *ctx_raw) {
    zzdds_java_waitset_release_ctx *ctx = (zzdds_java_waitset_release_ctx *)ctx_raw;
    JNIEnv *env = zidl_java_get_env();
    if (env != NULL) (*env)->DeleteGlobalRef(env, ctx->global_ref);
    free(ctx);
}

/* Resolves `cond`'s raw DDS_Condition handle regardless of its concrete
 * Java class -- mirrors zzdds_cpp.hpp's WaitSetSupport::resolve_handle
 * (an IsInstanceOf cascade here instead of dynamic_cast, same shape as
 * zidl's own generated zidl_java_unbox_as_DDS_Condition dispatcher in
 * dcps_jni.c, which this doesn't reuse only because that one is file-local
 * `static`, not because the logic needs to differ). */
static void *zzdds_java_resolve_condition_handle(JNIEnv *env, jobject cond) {
    void *raw = zzdds_java_unbox(env, cond);
    static zzdds_java_class_cache guard_cache = {0}, status_cache = {0}, read_cache = {0}, query_cache = {0};
    if (zzdds_java_get_or_cache_class(env, &guard_cache, "io/zzdds/dcps/GuardConditionImpl") &&
        (*env)->IsInstanceOf(env, cond, guard_cache.cls)) {
        return (void *)DDS_GuardCondition_as_DDS_Condition(raw);
    }
    if (zzdds_java_get_or_cache_class(env, &status_cache, "io/zzdds/dcps/StatusConditionImpl") &&
        (*env)->IsInstanceOf(env, cond, status_cache.cls)) {
        return (void *)DDS_StatusCondition_as_DDS_Condition(raw);
    }
    if (zzdds_java_get_or_cache_class(env, &query_cache, "io/zzdds/dcps/QueryConditionImpl") &&
        (*env)->IsInstanceOf(env, cond, query_cache.cls)) {
        return (void *)DDS_ReadCondition_as_DDS_Condition(DDS_QueryCondition_as_DDS_ReadCondition(raw));
    }
    if (zzdds_java_get_or_cache_class(env, &read_cache, "io/zzdds/dcps/ReadConditionImpl") &&
        (*env)->IsInstanceOf(env, cond, read_cache.cls)) {
        return (void *)DDS_ReadCondition_as_DDS_Condition(raw);
    }
    return raw; /* plain DDS_Condition (or an already-Condition-typed handle) */
}

/* Deliberately does NOT pre-check "is this condition already attached"
 * against any bookkeeping of its own before deciding whether to register a
 * release hook -- see this section's own top-of-file doc comment for why
 * that approach (tried, and iterated on, across three rounds of PR #62
 * review) was fundamentally the wrong tool. Always attempts the real
 * with-release registration and trusts out_accepted, computed atomically by
 * the Zig side itself. */
static jint JNICALL zzdds_java_waitset_attach_condition(JNIEnv *env, jobject self, jlong ptr, jobject cond) {
    (void)self;
    void *waitset = (void *)(intptr_t)ptr;
    if (cond == NULL) return (jint)DDS_WaitSet_attach_condition(waitset, NULL);
    void *h = zzdds_java_resolve_condition_handle(env, cond);

    /* Both allocation steps below must fully succeed before this attaches
     * anything -- an earlier revision fell back to a plain, hookless attach
     * (still returning DDS_RETCODE_OK) when either failed, on the theory
     * that "best effort, OOM just means no keepalive" was an acceptable
     * degradation. It isn't: that path let attach_condition() report
     * success while silently skipping the exact lifetime protection this
     * whole mechanism exists to provide, right when memory pressure makes
     * losing that protection most likely to actually matter (Greptile PR
     * #62 P1: "OOM creates hookless attachment"). Reporting the real,
     * standard DDS_RETCODE_OUT_OF_RESOURCES instead — mirroring how
     * attachConditionWithRelease's own WAKEUP_SLOTS-full case already
     * refuses to silently succeed — means an attach that returns OK is now
     * unconditionally a fully-protected one; a caller that ignores this
     * particular non-OK return code is no worse off than one that ignores
     * any other DDS_ReturnCode_t. */
    zzdds_java_waitset_release_ctx *ctx = malloc(sizeof(zzdds_java_waitset_release_ctx));
    if (ctx == NULL) return (jint)DDS_RETCODE_OUT_OF_RESOURCES;
    ctx->global_ref = (*env)->NewGlobalRef(env, cond);
    if (ctx->global_ref == NULL) {
        free(ctx);
        return (jint)DDS_RETCODE_OUT_OF_RESOURCES;
    }

    bool accepted = false;
    jint rc = (jint)zzdds_waitset_attach_condition_with_release(waitset, h, ctx, zzdds_java_waitset_release_trampoline, &accepted);
    if (rc != DDS_RETCODE_OK || !accepted) {
        /* Either the attach itself failed (ctx was never stored), or it
         * succeeded but as a no-op duplicate of an existing attachment
         * (ctx was still never stored -- the existing attachment's own
         * release_ctx/release_fn is untouched, exactly as documented).
         * Either way, release_trampoline will never run for this ctx; it's
         * safe -- and necessary -- to clean it up directly here. */
        (*env)->DeleteGlobalRef(env, ctx->global_ref);
        free(ctx);
    }
    return rc;
}

extern jobject zidl_java_box_DDS_Condition(JNIEnv *env, void *handle);
extern void DDS_Duration_t_from_java(JNIEnv *env, jobject obj, DDS_Duration_t *out);

/* Fills `list` from a leased WaitSet result (zzdds_waitset_wait_leased), then
 * frees the result whatever happens, releasing its holds. Each condition is
 * a new local ref to its attachment's own global ref, which zzdds holds
 * until the free, never a wrapper looked up by a handle that a concurrent
 * detach and delete could free first. A failed conversion (a pending Java
 * exception) is OUT_OF_RESOURCES, not the wait's own code. */
static jint zzdds_java_waitset_fill_leased(JNIEnv *env, jint rc, zzdds_waitset_result *r, jobject list) {
    jint out = rc;
    jmethodID clear_id = NULL, add_id = NULL;
    if (list != NULL) {
        jclass cls = (*env)->GetObjectClass(env, list);
        clear_id = (*env)->GetMethodID(env, cls, "clear", "()V");
        if (clear_id != NULL) add_id = (*env)->GetMethodID(env, cls, "add", "(Ljava/lang/Object;)Z");
        (*env)->DeleteLocalRef(env, cls);
        if (clear_id != NULL && add_id != NULL) {
            (*env)->CallVoidMethod(env, list, clear_id);
            uint32_t n = rc == DDS_RETCODE_OK ? zzdds_waitset_result_length(r) : 0;
            for (uint32_t i = 0; i < n && !(*env)->ExceptionCheck(env); ++i) {
                zzdds_java_waitset_release_ctx *ctx = (zzdds_java_waitset_release_ctx *)zzdds_waitset_result_release_ctx(r, i);
                jobject cond = ctx != NULL ? (*env)->NewLocalRef(env, ctx->global_ref)
                                           : zidl_java_box_DDS_Condition(env, (void *)zzdds_waitset_result_condition(r, i));
                if (cond == NULL) continue;
                (*env)->CallBooleanMethod(env, list, add_id, cond);
                (*env)->DeleteLocalRef(env, cond);
            }
        }
    }
    if ((*env)->ExceptionCheck(env)) {
        out = (jint)DDS_RETCODE_OUT_OF_RESOURCES;
        /* Leaves the exception pending for the caller, with no conditions. */
        if (list != NULL && clear_id != NULL) {
            jthrowable pending = (*env)->ExceptionOccurred(env);
            (*env)->ExceptionClear(env);
            (*env)->CallVoidMethod(env, list, clear_id);
            if (!(*env)->ExceptionCheck(env)) (*env)->Throw(env, pending);
            (*env)->DeleteLocalRef(env, pending);
        }
    }
    zzdds_waitset_result_free(r);
    return out;
}

static jint JNICALL zzdds_java_waitset_wait(JNIEnv *env, jobject self, jlong ptr, jobject active_conditions, jobject timeout) {
    (void)self;
    DDS_Duration_t c_timeout;
    const DDS_Duration_t *p_timeout = NULL;
    if (timeout != NULL) {
        memset(&c_timeout, 0, sizeof(c_timeout));
        DDS_Duration_t_from_java(env, timeout, &c_timeout);
        p_timeout = &c_timeout;
    }
    zzdds_waitset_result *r = NULL;
    jint rc = (jint)zzdds_waitset_wait_leased((void *)(intptr_t)ptr, p_timeout, &r);
    return zzdds_java_waitset_fill_leased(env, rc, r, active_conditions);
}

static jint JNICALL zzdds_java_waitset_get_conditions(JNIEnv *env, jobject self, jlong ptr, jobject attached_conditions) {
    (void)self;
    zzdds_waitset_result *r = NULL;
    jint rc = (jint)zzdds_waitset_get_conditions_leased((void *)(intptr_t)ptr, &r);
    return zzdds_java_waitset_fill_leased(env, rc, r, attached_conditions);
}

/* zidl's generated JNI_OnLoad calls this (--java-jni-onload-hook in
 * build.zig) with the loading thread's JNIEnv, before any Java code can
 * reach a WaitSet: it routes WaitSetImpl's attach, wait and get_conditions
 * through zzdds_java_waitset_attach_condition, zzdds_java_waitset_wait and
 * zzdds_java_waitset_get_conditions above. A failure leaves the generated
 * ones, without the keep-alive, rather than failing the library load. */
jint zzdds_java_on_load(JavaVM *vm, JNIEnv *env) {
    (void)vm;
    jclass cls = (*env)->FindClass(env, "io/zzdds/dcps/WaitSetImpl");
    if (cls == NULL) { (*env)->ExceptionClear(env); return 0; }
    /* Attach first: a wait reading release contexts needs attaches making them. */
    JNINativeMethod methods[] = {
        { (char *)"n_attach_condition", (char *)"(JLio/zzdds/dcps/Dcps$DDS$Condition;)I",
          (void *)zzdds_java_waitset_attach_condition },
        { (char *)"n_wait", (char *)"(JLjava/util/List;Lio/zzdds/dcps/Dcps$DDS$Duration_t;)I",
          (void *)zzdds_java_waitset_wait },
        { (char *)"n_get_conditions", (char *)"(JLjava/util/List;)I",
          (void *)zzdds_java_waitset_get_conditions },
    };
    if ((*env)->RegisterNatives(env, cls, methods, 3) != 0) (*env)->ExceptionClear(env);
    (*env)->DeleteLocalRef(env, cls);
    return 0;
}

/* ── TypeSupport registration: one native trampoline, ctx-carrying ──────
 *
 * zzdds_register_type_support_checked_ctx_batch passes one context to the
 * sample processor and the filter callbacks. The context owns the global
 * class reference.
 */
/* zidl's generated dcps_jni.c (compiled into this same libzzdds_jni.so)
 * already defines JNI_OnLoad and captures the JavaVM* into its own
 * zidl_java_vm exactly once, before any native method in this library can
 * be called from Java — a second JNI_OnLoad here would be a duplicate
 * symbol at link time, and a lazily-captured JavaVM* of our own (e.g. on
 * first registerTypeSupport call) would leave a real race: a transport
 * thread's key-hash dispatch could observe it still NULL if it raced the
 * very first registration. Reuse zidl's already-correct capture instead of
 * duplicating the mechanism. */
extern JNIEnv *zidl_java_get_env(void);

static JNIEnv *zzdds_java_get_env(void) {
    return zidl_java_get_env();
}

typedef struct {
    atomic_int refs;
    jclass cls;    /* global ref */
    /* The TypeSupport class's `static byte[] processSampleFromCdr(byte[]
     * payload, boolean keyOnly)`: decodes the sample, or its key alone, and
     * returns its key hash, throwing if it can't be constructed. */
    jmethodID mid;
    /* Optional: resolved from the type's own generated `getFieldFromCdr`
     * static method (see java.zig's `Generator.emitGetFieldFromCdr`). NULL
     * if the class has no such method (e.g. a hand-written TypeSupport
     * class predating this contract) -- CFT auto-filtering just doesn't
     * activate for that type, same as any other binding's TypeSupport with
     * a NULL get_field_fn. */
    jmethodID get_field_mid;
    jmethodID get_fields_mid; /* Optional batch projection alongside get_field_mid. */
} zzdds_java_ts_ctx;

/* Trampoline for zzdds_process_sample_ctx_fn (zzdds_c.h) -- calls the
 * type's processSampleFromCdr. Runs on zzdds's own long-lived native receive
 * thread, not entered via a JNI call from Java, so there is no enclosing
 * native-method frame to auto-release local references when this returns:
 * every jbyteArray created or returned here must be explicitly deleted on
 * every path, or repeated traffic accumulates local references without
 * bound for the life of the thread. A pending exception, the method's way
 * to reject the sample, is cleared (fatal to every subsequent JNI call on
 * this thread if not), as is a returned array shorter than the 16 bytes
 * GetByteArrayRegion is about to read.
 */
static int zzdds_java_process_sample_ctx(void *ctx_v, const uint8_t *payload, size_t len, int key_only, uint8_t hash_out[16]) {
    zzdds_java_ts_ctx *ctx = (zzdds_java_ts_ctx *)ctx_v;
    JNIEnv *env = zzdds_java_get_env();
    if (env == NULL) return -1;
    jbyteArray arr = (*env)->NewByteArray(env, (jsize)len);
    if (arr == NULL) {
        /* OOM: NewByteArray leaves an exception pending. */
        (*env)->ExceptionClear(env);
        return -1;
    }
    (*env)->SetByteArrayRegion(env, arr, 0, (jsize)len, (const jbyte *)payload);
    jbyteArray hash = (jbyteArray)(*env)->CallStaticObjectMethod(env, ctx->cls, ctx->mid, arr, key_only ? JNI_TRUE : JNI_FALSE);
    (*env)->DeleteLocalRef(env, arr);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        return -1;
    }
    if (hash == NULL) return -1;
    int rc = (*env)->GetArrayLength(env, hash) >= 16 ? 0 : -1;
    if (rc == 0) (*env)->GetByteArrayRegion(env, hash, 0, 16, (jbyte *)hash_out);
    (*env)->DeleteLocalRef(env, hash);
    return rc;
}

/* Trampoline for zzdds_get_field_from_cdr_ctx_fn (zzdds_c.h) -- calls the
 * type's generated `static Object getFieldFromCdr(byte[] payload, String
 * field)` (see java.zig's `Generator.emitGetFieldFromCdr`) and converts its
 * boxed Long/Double/String result into `*out`. Unlike the C/C++ backends'
 * generated get_field_from_cdr, there is no dangling-pointer hazard to
 * design `scratch` around on the Java side -- the JVM's GC keeps a returned
 * String's backing memory alive on its own -- but the wire contract (a
 * caller-supplied `scratch` buffer for the matched string's bytes) is fixed
 * by zzdds_c.h for every ctx-carrying binding alike, so this still copies
 * into it rather than inventing a Java-only shortcut.
 */
/* Shared Java Object -> zzdds_filter_value conversion used by both
 * zzdds_java_get_field_from_cdr_ctx (which copies UTF-8 string bytes into
 * `scratch`) and zzdds_java_cft_get (which pins a UTF-8 jbyteArray in
 * `kept_arrays`/`kept_bytes` until zzdds_cft_match_sample returns).
 *
 * Returns true on a recognized scalar/string/Float128 value; if a string was
 * converted and `out_kept_array` is non-NULL, `*out_kept_array` / `*out_kept_bytes`
 * receive the pinned UTF-8 byte array to release after evaluation. */
static bool zzdds_java_fill_filter_value(
    JNIEnv *env,
    jobject result,
    zzdds_filter_value *out,
    uint8_t *scratch, size_t scratch_len,
    jbyteArray *out_kept_array, jbyte **out_kept_bytes)
{
    /* Benign race across concurrent first calls (see emitBoxHelper's own
     * doc comment on this exact pattern): FindClass/GetMethodID are
     * idempotent, so a redundant lookup is harmless. */
    static jclass string_cls = NULL, long_cls = NULL, bigint_cls = NULL;
    static jclass float_cls = NULL, double_cls = NULL, f128_cls = NULL;
    static jmethodID get_bytes_mid = NULL, long_value_mid = NULL;
    static jmethodID bigint_signum_mid = NULL, bigint_bitlen_mid = NULL, bigint_long_mid = NULL;
    static jmethodID float_value_mid = NULL, double_value_mid = NULL;
    static jfieldID f128_high_fid = NULL, f128_low_fid = NULL;
    static jobject utf8_charset = NULL;

    if (string_cls == NULL) {
        jclass local = (*env)->FindClass(env, "java/lang/String");
        if (local != NULL) {
            jclass global = (jclass)(*env)->NewGlobalRef(env, local);
            (*env)->DeleteLocalRef(env, local);
            get_bytes_mid = (*env)->GetMethodID(env, global, "getBytes", "(Ljava/nio/charset/Charset;)[B");
            jclass cs_cls = (*env)->FindClass(env, "java/nio/charset/StandardCharsets");
            if (cs_cls != NULL) {
                jfieldID utf8_fid = (*env)->GetStaticFieldID(env, cs_cls, "UTF_8", "Ljava/nio/charset/Charset;");
                if (utf8_fid != NULL) {
                    jobject cs_local = (*env)->GetStaticObjectField(env, cs_cls, utf8_fid);
                    if (cs_local != NULL) {
                        utf8_charset = (*env)->NewGlobalRef(env, cs_local);
                        (*env)->DeleteLocalRef(env, cs_local);
                    }
                }
                (*env)->DeleteLocalRef(env, cs_cls);
            }
            string_cls = global;
        } else {
            (*env)->ExceptionClear(env);
        }
    }
    if (long_cls == NULL) {
        jclass local = (*env)->FindClass(env, "java/lang/Long");
        if (local != NULL) {
            jclass global = (jclass)(*env)->NewGlobalRef(env, local);
            (*env)->DeleteLocalRef(env, local);
            long_value_mid = (*env)->GetMethodID(env, global, "longValue", "()J");
            long_cls = global;
        } else {
            (*env)->ExceptionClear(env);
        }
    }
    if (bigint_cls == NULL) {
        jclass local = (*env)->FindClass(env, "java/math/BigInteger");
        if (local != NULL) {
            jclass global = (jclass)(*env)->NewGlobalRef(env, local);
            (*env)->DeleteLocalRef(env, local);
            bigint_signum_mid = (*env)->GetMethodID(env, global, "signum", "()I");
            bigint_bitlen_mid = (*env)->GetMethodID(env, global, "bitLength", "()I");
            bigint_long_mid = (*env)->GetMethodID(env, global, "longValue", "()J");
            bigint_cls = global;
        } else {
            (*env)->ExceptionClear(env);
        }
    }
    if (float_cls == NULL) {
        jclass local = (*env)->FindClass(env, "java/lang/Float");
        if (local != NULL) {
            jclass global = (jclass)(*env)->NewGlobalRef(env, local);
            (*env)->DeleteLocalRef(env, local);
            float_value_mid = (*env)->GetMethodID(env, global, "floatValue", "()F");
            float_cls = global;
        } else {
            (*env)->ExceptionClear(env);
        }
    }
    if (double_cls == NULL) {
        jclass local = (*env)->FindClass(env, "java/lang/Double");
        if (local != NULL) {
            jclass global = (jclass)(*env)->NewGlobalRef(env, local);
            (*env)->DeleteLocalRef(env, local);
            double_value_mid = (*env)->GetMethodID(env, global, "doubleValue", "()D");
            double_cls = global;
        } else {
            (*env)->ExceptionClear(env);
        }
    }
    if (f128_cls == NULL) {
        jclass local = (*env)->FindClass(env, "io/zidl/cdr/Float128");
        if (local != NULL) {
            jclass global = (jclass)(*env)->NewGlobalRef(env, local);
            (*env)->DeleteLocalRef(env, local);
            f128_high_fid = (*env)->GetFieldID(env, global, "high", "J");
            f128_low_fid = (*env)->GetFieldID(env, global, "low", "J");
            if (f128_high_fid != NULL && f128_low_fid != NULL) {
                f128_cls = global;
            } else {
                (*env)->ExceptionClear(env);
                (*env)->DeleteGlobalRef(env, global);
            }
        } else {
            (*env)->ExceptionClear(env);
        }
    }

    if (string_cls != NULL && (*env)->IsInstanceOf(env, result, string_cls)) {
        if (get_bytes_mid == NULL || utf8_charset == NULL) return false;
        jbyteArray bytes = (jbyteArray)(*env)->CallObjectMethod(env, result, get_bytes_mid, utf8_charset);
        if ((*env)->ExceptionCheck(env) || bytes == NULL) {
            (*env)->ExceptionClear(env);
            return false;
        }
        jsize len = (*env)->GetArrayLength(env, bytes);
        if (len < 0) {
            (*env)->DeleteLocalRef(env, bytes);
            return false;
        }
        if (scratch != NULL) {
            if ((size_t)len > scratch_len) {
                (*env)->DeleteLocalRef(env, bytes);
                return false;
            }
            if (len > 0) (*env)->GetByteArrayRegion(env, bytes, 0, len, (jbyte *)scratch);
            (*env)->DeleteLocalRef(env, bytes);
            out->kind = 0;
            out->s_ptr = scratch;
            out->s_len = (size_t)len;
            return true;
        }
        if (out_kept_array != NULL && out_kept_bytes != NULL) {
            jbyte *ptr = (*env)->GetByteArrayElements(env, bytes, NULL);
            if (ptr == NULL) {
                (*env)->ExceptionClear(env);
                (*env)->DeleteLocalRef(env, bytes);
                return false;
            }
            out->kind = 0;
            out->s_ptr = (const uint8_t *)ptr;
            out->s_len = (size_t)len;
            *out_kept_array = bytes;
            *out_kept_bytes = ptr;
            return true;
        }
        (*env)->DeleteLocalRef(env, bytes);
        return false;
    }
    if (long_cls != NULL && (*env)->IsInstanceOf(env, result, long_cls)) {
        out->kind = 1;
        out->i = (int64_t)(*env)->CallLongMethod(env, result, long_value_mid);
        return true;
    }
    if (bigint_cls != NULL && (*env)->IsInstanceOf(env, result, bigint_cls)) {
        jint signum = (*env)->CallIntMethod(env, result, bigint_signum_mid);
        jint bitlen = (*env)->CallIntMethod(env, result, bigint_bitlen_mid);
        if (signum >= 0 && bitlen <= 64) {
            out->kind = 2;
            out->u = (uint64_t)(*env)->CallLongMethod(env, result, bigint_long_mid);
            return true;
        }
        if (signum < 0 && bitlen <= 63) {
            out->kind = 1;
            out->i = (int64_t)(*env)->CallLongMethod(env, result, bigint_long_mid);
            return true;
        }
        return false;
    }
    if (float_cls != NULL && (*env)->IsInstanceOf(env, result, float_cls)) {
        out->kind = 3;
        out->f = (double)(*env)->CallFloatMethod(env, result, float_value_mid);
        return true;
    }
    if (double_cls != NULL && (*env)->IsInstanceOf(env, result, double_cls)) {
        out->kind = 4;
        out->f = (*env)->CallDoubleMethod(env, result, double_value_mid);
        return true;
    }
    if (f128_cls != NULL && (*env)->IsInstanceOf(env, result, f128_cls)) {
        uint64_t hi = (uint64_t)(*env)->GetLongField(env, result, f128_high_fid);
        uint64_t lo = (uint64_t)(*env)->GetLongField(env, result, f128_low_fid);
        for (int i = 0; i < 8; i++) {
            int shift = (7 - i) * 8;
            out->f128_bytes[i] = (uint8_t)(hi >> shift);
            out->f128_bytes[i + 8] = (uint8_t)(lo >> shift);
        }
        out->kind = 5;
        return true;
    }
    return false;
}

/* Filter names are byte ranges. Keep the scalar name limit for batches. */
static jstring zzdds_java_field_name(JNIEnv *env, const char *field, size_t len) {
    char name[128];
    if (len >= sizeof(name)) return NULL;
    memcpy(name, field, len);
    name[len] = '\0';
    return zidl_java_from_utf8(env, name);
}

static bool zzdds_java_get_fields_from_cdr_ctx(
    void *ctx_v, const uint8_t *payload, size_t payload_len,
    zzdds_filter_field *fields, size_t count)
{
    zzdds_java_ts_ctx *ctx = (zzdds_java_ts_ctx *)ctx_v;
    if (!ctx->get_fields_mid || payload_len > INT32_MAX || count > INT32_MAX) return false;
    JNIEnv *env = zzdds_java_get_env();
    if (!env) return false;
    /* A native receive thread may stay attached across many evaluations. */
    if ((*env)->PushLocalFrame(env, 16) < 0) {
        (*env)->ExceptionClear(env);
        return false;
    }
    bool ok = false;
    jclass string_class = (*env)->FindClass(env, "java/lang/String");
    if (!string_class) goto done;
    jobjectArray names = (*env)->NewObjectArray(env, (jsize)count, string_class, NULL);
    if (!names) goto done;
    for (jsize i = 0; i < (jsize)count; ++i) {
        jstring name = zzdds_java_field_name(env, fields[i].name, fields[i].name_len);
        if (!name) goto done;
        (*env)->SetObjectArrayElement(env, names, i, name);
        (*env)->DeleteLocalRef(env, name);
        if ((*env)->ExceptionCheck(env)) goto done;
    }
    jbyteArray data = (*env)->NewByteArray(env, (jsize)payload_len);
    if (!data) goto done;
    if (payload_len) {
        (*env)->SetByteArrayRegion(env, data, 0, (jsize)payload_len, (const jbyte *)payload);
        if ((*env)->ExceptionCheck(env)) goto done;
    }
    jobjectArray values = (jobjectArray)(*env)->CallStaticObjectMethod(env, ctx->cls, ctx->get_fields_mid, data, names);
    if ((*env)->ExceptionCheck(env) || !values || (*env)->GetArrayLength(env, values) != (jsize)count) goto done;
    for (jsize i = 0; i < (jsize)count; ++i) {
        jobject value = (*env)->GetObjectArrayElement(env, values, i);
        if ((*env)->ExceptionCheck(env)) goto done;
        if (!value) continue;
        /* Missing and oversized values leave the slot at MISSING. */
        zzdds_filter_field *f = &fields[i];
        zzdds_java_fill_filter_value(env, value, &f->value, f->scratch, f->scratch_len, NULL, NULL);
        (*env)->DeleteLocalRef(env, value);
        if ((*env)->ExceptionCheck(env)) goto done;
    }
    ok = true;
done:
    if (!ok) (*env)->ExceptionClear(env);
    (*env)->PopLocalFrame(env, NULL);
    return ok;
}

static bool zzdds_java_get_field_from_cdr_ctx(
    void *ctx_v,
    const uint8_t *payload, size_t payload_len,
    const char *field, size_t field_len,
    zzdds_filter_value *out,
    uint8_t *scratch, size_t scratch_len)
{
    zzdds_java_ts_ctx *ctx = (zzdds_java_ts_ctx *)ctx_v;
    if (ctx->get_field_mid == NULL) return false;
    JNIEnv *env = zzdds_java_get_env();
    if (env == NULL) return false;

    jbyteArray arr = (*env)->NewByteArray(env, (jsize)payload_len);
    if (arr == NULL) {
        (*env)->ExceptionClear(env);
        return false;
    }
    if (payload_len > 0) {
        (*env)->SetByteArrayRegion(env, arr, 0, (jsize)payload_len, (const jbyte *)payload);
    }

    jstring jfield = zzdds_java_field_name(env, field, field_len);
    if (jfield == NULL) {
        (*env)->ExceptionClear(env);
        (*env)->DeleteLocalRef(env, arr);
        return false;
    }

    jobject result = (*env)->CallStaticObjectMethod(env, ctx->cls, ctx->get_field_mid, arr, jfield);
    (*env)->DeleteLocalRef(env, arr);
    (*env)->DeleteLocalRef(env, jfield);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        if (result != NULL) (*env)->DeleteLocalRef(env, result);
        return false;
    }
    if (result == NULL) return false;

    bool ok = zzdds_java_fill_filter_value(env, result, out, scratch, scratch_len, NULL, NULL);
    (*env)->DeleteLocalRef(env, result);
    return ok;
}

static void zzdds_java_ts_ctx_release(void *ctx_v) {
    zzdds_java_ts_ctx *ctx = (zzdds_java_ts_ctx *)ctx_v;
    if (atomic_fetch_sub(&ctx->refs, 1) != 1) return;
    JNIEnv *env = zzdds_java_get_env();
    if (env != NULL) (*env)->DeleteGlobalRef(env, ctx->cls);
    free(ctx);
}

/* A type's key projection: its generated `static byte[]
 * projectKeyFromCdr(byte[] sample)`. Separate from zzdds_java_ts_ctx: the
 * participant keeps a projection, and releases it, independently of the
 * registration, which a later registration of the type replaces. */
typedef struct {
    jclass cls; /* global ref */
    jmethodID mid;
} zzdds_java_projection_ctx;

/* zzdds_project_key_fn for Java. Runs on zzdds's receive thread as well as
 * the writing thread, so, as zzdds_java_compute_key_hash_impl, it deletes
 * every local reference and clears any exception it causes. */
static DDS_ReturnCode_t zzdds_java_project_key(void *ctx_v, const uint8_t *sample, size_t sample_len, uint8_t *out, size_t out_size, size_t *out_len)
{
    zzdds_java_projection_ctx *ctx = (zzdds_java_projection_ctx *)ctx_v;
    JNIEnv *env = zzdds_java_get_env();
    if (env == NULL || sample_len > INT32_MAX) return DDS_RETCODE_ERROR;
    jbyteArray arr = (*env)->NewByteArray(env, (jsize)sample_len);
    if (arr == NULL) {
        (*env)->ExceptionClear(env);
        return DDS_RETCODE_ERROR;
    }
    (*env)->SetByteArrayRegion(env, arr, 0, (jsize)sample_len, (const jbyte *)sample);
    jbyteArray key = (jbyteArray)(*env)->CallStaticObjectMethod(env, ctx->cls, ctx->mid, arr);
    (*env)->DeleteLocalRef(env, arr);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        return DDS_RETCODE_ERROR;
    }
    if (key == NULL) return DDS_RETCODE_ERROR;
    jsize len = (*env)->GetArrayLength(env, key);
    *out_len = (size_t)len;
    DDS_ReturnCode_t rc = DDS_RETCODE_PRECONDITION_NOT_MET;
    if ((size_t)len <= out_size) {
        if (len > 0) (*env)->GetByteArrayRegion(env, key, 0, len, (jbyte *)out);
        rc = DDS_RETCODE_OK;
    }
    (*env)->DeleteLocalRef(env, key);
    return rc;
}

static void zzdds_java_projection_ctx_deinit(void *ctx_v)
{
    zzdds_java_projection_ctx *ctx = (zzdds_java_projection_ctx *)ctx_v;
    JNIEnv *env = zzdds_java_get_env();
    if (env != NULL) (*env)->DeleteGlobalRef(env, ctx->cls);
    free(ctx);
}

/* Installs the type's projectKeyFromCdr as its key projection, when it has
 * one: generated with --plugin zzdds. Without one, an instance
 * keeps its first sample whole. */
static void zzdds_java_set_key_projection(JNIEnv *env, void *participant, const char *type_name, jclass typeClass)
{
    jmethodID mid = (*env)->GetStaticMethodID(env, typeClass, "projectKeyFromCdr", "([B)[B");
    if (mid == NULL) {
        (*env)->ExceptionClear(env);
        return;
    }
    zzdds_java_projection_ctx *ctx = malloc(sizeof(*ctx));
    if (ctx == NULL) return;
    ctx->cls = (jclass)(*env)->NewGlobalRef(env, typeClass);
    ctx->mid = mid;
    if (ctx->cls == NULL || zzdds_set_key_projection(participant, type_name, zzdds_java_project_key, ctx, zzdds_java_projection_ctx_deinit) != DDS_RETCODE_OK) {
        /* Not installed: the context is still ours. */
        if (ctx->cls != NULL) (*env)->DeleteGlobalRef(env, ctx->cls);
        free(ctx);
    }
}

JNIEXPORT jint JNICALL Java_io_zzdds_runtime_ZzddsRuntime_registerTypeSupport(
    JNIEnv *env, jclass self_cls, jobject participant, jstring typeName, jclass typeClass)
{
    (void)self_cls;
    static zzdds_java_class_cache type_check_cache = {0};
    if (!zzdds_java_require_non_null(env, participant, "participant")) return -1;
    if (!zzdds_java_require_instance_of(env, participant, &type_check_cache, "io/zzdds/dcps/DomainParticipantImpl", "participant")) return -1;
    void *p = zzdds_java_unbox(env, participant);
    if (!zzdds_java_require_non_null(env, (jobject)typeName, "typeName")) return -1;
    if (!zzdds_java_require_non_null(env, (jobject)typeClass, "typeClass")) return -1;

    zzdds_java_ts_ctx *ctx = malloc(sizeof(*ctx));
    if (ctx == NULL) return -1;
    ctx->cls = (jclass)(*env)->NewGlobalRef(env, typeClass);
    if (ctx->cls == NULL) {
        free(ctx);
        return -1;
    }
    /* Both required: every registration validates its samples. A missing
     * one leaves its NoSuchMethodError/NoSuchFieldError pending. */
    ctx->mid = (*env)->GetStaticMethodID(env, typeClass, "processSampleFromCdr", "([BZ)[B");
    jfieldID has_key_fid = ctx->mid != NULL ? (*env)->GetStaticFieldID(env, typeClass, "HAS_KEY", "Z") : NULL;
    if (has_key_fid == NULL) {
        (*env)->DeleteGlobalRef(env, ctx->cls);
        free(ctx);
        return -1;
    }
    int has_key = (*env)->GetStaticBooleanField(env, typeClass, has_key_fid) ? 1 : 0;
    ctx->get_field_mid = (*env)->GetStaticMethodID(env, typeClass, "getFieldFromCdr", "([BLjava/lang/String;)Ljava/lang/Object;");
    if (ctx->get_field_mid == NULL) (*env)->ExceptionClear(env);
    ctx->get_fields_mid = (*env)->GetStaticMethodID(env, typeClass, "getFieldsFromCdr", "([B[Ljava/lang/String;)[Ljava/lang/Object;");
    if (!ctx->get_fields_mid) (*env)->ExceptionClear(env);

    char *type_name_c = zidl_java_to_utf8(env, typeName, malloc);
    if (type_name_c == NULL) {
        (*env)->DeleteGlobalRef(env, ctx->cls);
        free(ctx);
        return -1;
    }
    /* Only wire each optional trampoline in when the class actually has the
     * matching method to call -- passing it unconditionally would still
     * behave correctly (each trampoline checks its own mid and reports "no
     * value", which zzdds's filter evaluator already treats as a safe
     * default), but skips a pointless JNI round trip for a class that will
     * never resolve one. */
    zzdds_get_field_from_cdr_ctx_fn get_field_fn = ctx->get_field_mid != NULL ? zzdds_java_get_field_from_cdr_ctx : NULL;
    zzdds_get_fields_from_cdr_fn batch = get_field_fn && ctx->get_fields_mid ? zzdds_java_get_fields_from_cdr_ctx : NULL;
    /* Keep a local reference until registration returns. The participant
     * releases its reference even on rejection, but early ABI failures
     * (e.g. adapter allocation) never reach the participant. */
    atomic_init(&ctx->refs, 2);
    int rc = zzdds_register_type_support_checked_ctx_batch(p, type_name_c, zzdds_java_process_sample_ctx,
        has_key, get_field_fn, batch, ctx, zzdds_java_ts_ctx_release);
    /* Refused: the context is still ours. A repeat is refused too, as this
     * context is new, so a type registers once per participant. */
    if (rc != 0 && atomic_load(&ctx->refs) == 2) zzdds_java_ts_ctx_release(ctx);
    zzdds_java_ts_ctx_release(ctx);
    if (rc == 0) {
        zzdds_java_set_key_projection(env, p, type_name_c, typeClass);
        /* Java's generated getters are slower than reading the type's
         * TypeObjects in every filter benchmark, so auto reads through them. */
        (void)zzdds_set_type_field_access_auto(p, type_name_c, ZZDDS_FIELD_ACCESS_DYNAMIC);
    }
    free(type_name_c);

    return rc;
}

JNIEXPORT jint JNICALL Java_io_zzdds_runtime_ZzddsRuntime_registerTypeMetadata(
    JNIEnv *env, jclass self_cls, jobject participant, jstring typeName, jbyteArray typeInformation, jbyteArray typeObjects)
{
    (void)self_cls;
    static zzdds_java_class_cache type_check_cache = {0};
    if (!zzdds_java_require_non_null(env, participant, "participant")) return DDS_RETCODE_BAD_PARAMETER;
    if (!zzdds_java_require_instance_of(env, participant, &type_check_cache, "io/zzdds/dcps/DomainParticipantImpl", "participant")) return DDS_RETCODE_BAD_PARAMETER;
    if (!zzdds_java_require_non_null(env, (jobject)typeName, "typeName")) return DDS_RETCODE_BAD_PARAMETER;
    if (!zzdds_java_require_non_null(env, (jobject)typeInformation, "typeInformation")) return DDS_RETCODE_BAD_PARAMETER;
    if (!zzdds_java_require_non_null(env, (jobject)typeObjects, "typeObjects")) return DDS_RETCODE_BAD_PARAMETER;
    void *p = zzdds_java_unbox(env, participant);

    /* zzdds copies both, so the arrays are released as soon as it returns. */
    jsize ti_len = (*env)->GetArrayLength(env, typeInformation);
    jsize to_len = (*env)->GetArrayLength(env, typeObjects);
    jbyte *ti = (*env)->GetByteArrayElements(env, typeInformation, NULL);
    if (ti == NULL) return DDS_RETCODE_OUT_OF_RESOURCES;
    jbyte *to = (*env)->GetByteArrayElements(env, typeObjects, NULL);
    if (to == NULL) {
        (*env)->ReleaseByteArrayElements(env, typeInformation, ti, JNI_ABORT);
        return DDS_RETCODE_OUT_OF_RESOURCES;
    }
    char *type_name_c = zidl_java_to_utf8(env, typeName, malloc);
    DDS_ReturnCode_t rc = type_name_c == NULL
        ? DDS_RETCODE_OUT_OF_RESOURCES
        : zzdds_register_type_metadata(p, type_name_c, (const uint8_t *)ti, (size_t)ti_len, (const uint8_t *)to, (size_t)to_len);
    free(type_name_c);
    (*env)->ReleaseByteArrayElements(env, typeObjects, to, JNI_ABORT);
    (*env)->ReleaseByteArrayElements(env, typeInformation, ti, JNI_ABORT);
    return rc;
}

JNIEXPORT jlong JNICALL Java_io_zzdds_runtime_ZzddsRuntime_registerInstanceRaw(
    JNIEnv *env, jclass self_cls, jobject writer, jbyteArray keyHash, jbyteArray keyCdr)
{
    (void)self_cls;
    static zzdds_java_class_cache type_check_cache = {0};
    if (!zzdds_java_require_non_null(env, writer, "writer")) return 0;
    if (!zzdds_java_require_instance_of(env, writer, &type_check_cache, "io/zzdds/dcps/DataWriterImpl", "writer")) return 0;
    void *w = zzdds_java_unbox(env, writer);
    if (w == NULL) return 0;
    jbyte hash_buf[16];
    (*env)->GetByteArrayRegion(env, keyHash, 0, 16, hash_buf);
    /* The key-only CDR is optional: a null keyCdr registers without one. */
    jbyte *key = NULL;
    jsize key_len = 0;
    if (keyCdr != NULL) {
        key_len = (*env)->GetArrayLength(env, keyCdr);
        key = (*env)->GetByteArrayElements(env, keyCdr, NULL);
        if (key == NULL) return 0;
    }
    DDS_InstanceHandle_t h = zzdds_register_instance_raw(w, (const uint8_t *)hash_buf, (const uint8_t *)key, (size_t)key_len);
    if (key != NULL) (*env)->ReleaseByteArrayElements(env, keyCdr, key, JNI_ABORT);
    return (jlong)h;
}

/* get_key_value's key for `handle`'s instance on a writer (is_writer) or
 * reader, as a new byte[] in *out, and whether it is key-only CDR in
 * *key_only. Reads into a stack buffer and, for a larger key, again at the
 * size zzdds reports: a stored key never changes. Returns a DDS return code. */
static jint zzdds_java_get_key_value(JNIEnv *env, void *entity, bool is_writer, jlong handle, jbyteArray *out, bool *key_only)
{
    uint8_t stack_buf[4096];
    uint8_t *buf = stack_buf;
    size_t size = sizeof(stack_buf);
    size_t len = 0;
    int key_only_c = 0;
    DDS_ReturnCode_t rc;
    for (;;) {
        rc = is_writer
            ? zzdds_get_key_value_writer(entity, (DDS_InstanceHandle_t)handle, buf, size, &len, &key_only_c)
            : zzdds_get_key_value_reader(entity, (DDS_InstanceHandle_t)handle, buf, size, &len, &key_only_c);
        if (rc != DDS_RETCODE_PRECONDITION_NOT_MET || buf != stack_buf) break;
        buf = malloc(len);
        if (buf == NULL) return (jint)DDS_RETCODE_OUT_OF_RESOURCES;
        size = len;
    }
    if (rc == DDS_RETCODE_OK) {
        *out = len <= INT32_MAX ? (*env)->NewByteArray(env, (jsize)len) : NULL;
        if (*out == NULL) rc = DDS_RETCODE_OUT_OF_RESOURCES;
        else (*env)->SetByteArrayRegion(env, *out, 0, (jsize)len, (const jbyte *)buf);
        *key_only = key_only_c != 0;
    }
    if (buf != stack_buf) free(buf);
    return (jint)rc;
}

/* Puts get_key_value's key in payloadOut[0] and, if keyOnlyOut is not null,
 * whether it is key-only CDR in keyOnlyOut[0]. */
static jint zzdds_java_get_key_value_out(JNIEnv *env, void *entity, bool is_writer, jlong handle, jobjectArray payloadOut, jbooleanArray keyOnlyOut)
{
    jbyteArray payload = NULL;
    bool key_only = false;
    jint rc = zzdds_java_get_key_value(env, entity, is_writer, handle, &payload, &key_only);
    if (rc != DDS_RETCODE_OK) return rc;
    (*env)->SetObjectArrayElement(env, payloadOut, 0, payload);
    if (keyOnlyOut != NULL) {
        jboolean k = key_only ? JNI_TRUE : JNI_FALSE;
        (*env)->SetBooleanArrayRegion(env, keyOnlyOut, 0, 1, &k);
    }
    return rc;
}

JNIEXPORT jint JNICALL Java_io_zzdds_runtime_ZzddsRuntime_getKeyValueWriter(
    JNIEnv *env, jclass self_cls, jobject writer, jlong handle, jobjectArray payloadOut, jbooleanArray keyOnlyOut)
{
    (void)self_cls;
    static zzdds_java_class_cache type_check_cache = {0};
    if (!zzdds_java_require_non_null(env, writer, "writer")) return (jint)DDS_RETCODE_BAD_PARAMETER;
    if (!zzdds_java_require_non_null(env, payloadOut, "payloadOut")) return (jint)DDS_RETCODE_BAD_PARAMETER;
    if (!zzdds_java_require_instance_of(env, writer, &type_check_cache, "io/zzdds/dcps/DataWriterImpl", "writer")) return (jint)DDS_RETCODE_BAD_PARAMETER;
    void *w = zzdds_java_unbox(env, writer);
    if (w == NULL) return (jint)DDS_RETCODE_BAD_PARAMETER;
    return zzdds_java_get_key_value_out(env, w, true, handle, payloadOut, keyOnlyOut);
}

JNIEXPORT jlong JNICALL Java_io_zzdds_runtime_ZzddsRuntime_lookupInstanceWriterRaw(
    JNIEnv *env, jclass self_cls, jobject writer, jbyteArray keyHash)
{
    (void)self_cls;
    static zzdds_java_class_cache type_check_cache = {0};
    if (!zzdds_java_require_non_null(env, writer, "writer")) return 0;
    if (!zzdds_java_require_instance_of(env, writer, &type_check_cache, "io/zzdds/dcps/DataWriterImpl", "writer")) return 0;
    void *w = zzdds_java_unbox(env, writer);
    if (w == NULL) return 0;
    jbyte hash_buf[16];
    (*env)->GetByteArrayRegion(env, keyHash, 0, 16, hash_buf);
    return (jlong)zzdds_lookup_instance_writer(w, (const uint8_t *)hash_buf);
}

/* ── get_key_value / lookup_instance (reader) ─────────────────────────── */

JNIEXPORT jint JNICALL Java_io_zzdds_runtime_ZzddsRuntime_getKeyValueReader(
    JNIEnv *env, jclass self_cls, jobject reader, jlong handle, jobjectArray payloadOut, jbooleanArray keyOnlyOut)
{
    (void)self_cls;
    static zzdds_java_class_cache type_check_cache = {0};
    if (!zzdds_java_require_non_null(env, reader, "reader")) return (jint)DDS_RETCODE_BAD_PARAMETER;
    if (!zzdds_java_require_non_null(env, payloadOut, "payloadOut")) return (jint)DDS_RETCODE_BAD_PARAMETER;
    if (!zzdds_java_require_instance_of(env, reader, &type_check_cache, "io/zzdds/dcps/DataReaderImpl", "reader")) return (jint)DDS_RETCODE_BAD_PARAMETER;
    void *r = zzdds_java_unbox(env, reader);
    if (r == NULL) return (jint)DDS_RETCODE_BAD_PARAMETER;
    return zzdds_java_get_key_value_out(env, r, false, handle, payloadOut, keyOnlyOut);
}

JNIEXPORT jlong JNICALL Java_io_zzdds_runtime_ZzddsRuntime_lookupInstanceReaderRaw(
    JNIEnv *env, jclass self_cls, jobject reader, jbyteArray keyHash)
{
    (void)self_cls;
    static zzdds_java_class_cache type_check_cache = {0};
    if (!zzdds_java_require_non_null(env, reader, "reader")) return 0;
    if (!zzdds_java_require_instance_of(env, reader, &type_check_cache, "io/zzdds/dcps/DataReaderImpl", "reader")) return 0;
    void *r = zzdds_java_unbox(env, reader);
    if (r == NULL) return 0;
    jbyte hash_buf[16];
    (*env)->GetByteArrayRegion(env, keyHash, 0, 16, hash_buf);
    return (jlong)zzdds_lookup_instance_reader(r, (const uint8_t *)hash_buf);
}

/* ── ContentFilteredTopic matching ──────────────────────────────────────
 *
 * Explicit cftMatchSample calls use the caller's FieldAccessor for each
 * lookup. Automatic reader filtering uses the registered CDR callbacks.
 */
#define ZZDDS_JAVA_CFT_MAX_STRINGS 8

typedef struct {
    JNIEnv *env;
    jobject accessor;
    jmethodID get_mid;
    jbyteArray kept_arrays[ZZDDS_JAVA_CFT_MAX_STRINGS];
    jbyte *kept_bytes[ZZDDS_JAVA_CFT_MAX_STRINGS];
    size_t kept_count;
} zzdds_java_cft_ctx;

static bool zzdds_java_cft_get(void *ctx_v, const char *field, size_t field_len, zzdds_filter_value *out) {
    zzdds_java_cft_ctx *ctx = (zzdds_java_cft_ctx *)ctx_v;
    JNIEnv *env = ctx->env;
    /* If a previous field lookup already threw, do not call back into Java. */
    if ((*env)->ExceptionCheck(env)) return false;

    char field_buf[128];
    if (field_len >= sizeof(field_buf)) return false;
    memcpy(field_buf, field, field_len);
    field_buf[field_len] = '\0';

    /* On failure the OutOfMemoryError stays pending, as an accessor's would. */
    jstring jfield = zidl_java_from_utf8(env, field_buf);
    if (jfield == NULL) return false;
    jobject result = (*env)->CallObjectMethod(env, ctx->accessor, ctx->get_mid, jfield);
    (*env)->DeleteLocalRef(env, jfield);
    /* Leave any accessor exception pending so cftMatchSample propagates it
     * to the Java caller after releasing kept byte arrays. */
    if ((*env)->ExceptionCheck(env)) {
        if (result != NULL) (*env)->DeleteLocalRef(env, result);
        return false;
    }
    if (result == NULL) return false;

    jbyteArray kept_arr = NULL;
    jbyte *kept_ptr = NULL;
    bool can_keep = ctx->kept_count < ZZDDS_JAVA_CFT_MAX_STRINGS;
    bool ok = zzdds_java_fill_filter_value(
        env,
        result,
        out,
        NULL,
        0,
        can_keep ? &kept_arr : NULL,
        can_keep ? &kept_ptr : NULL
    );
    (*env)->DeleteLocalRef(env, result);
    if (ok && kept_arr != NULL) {
        ctx->kept_arrays[ctx->kept_count] = kept_arr;
        ctx->kept_bytes[ctx->kept_count] = kept_ptr;
        ctx->kept_count++;
    }
    return ok;
}

JNIEXPORT jboolean JNICALL Java_io_zzdds_runtime_ZzddsRuntime_cftMatchSample(
    JNIEnv *env, jclass self_cls, jobject cft, jobject accessor)
{
    (void)self_cls;
    if (cft == NULL) return JNI_TRUE; /* "no content filter" -- see this file's own top-of-section comment */
    static zzdds_java_class_cache type_check_cache = {0};
    if (!zzdds_java_require_instance_of(env, cft, &type_check_cache, "io/zzdds/dcps/ContentFilteredTopicImpl", "cft")) return JNI_FALSE;
    if (!zzdds_java_require_non_null(env, accessor, "accessor")) return JNI_FALSE;
    void *c = zzdds_java_unbox(env, cft);

    jclass acc_cls = (*env)->GetObjectClass(env, accessor);
    jmethodID get_mid = (*env)->GetMethodID(env, acc_cls, "get", "(Ljava/lang/String;)Ljava/lang/Object;");
    if (get_mid == NULL) return JNI_TRUE;

    zzdds_java_cft_ctx ctx = { .env = env, .accessor = accessor, .get_mid = get_mid, .kept_count = 0 };
    bool matched = zzdds_cft_match_sample(c, &ctx, zzdds_java_cft_get);

    for (size_t i = 0; i < ctx.kept_count; i++) {
        (*env)->ReleaseByteArrayElements(env, ctx.kept_arrays[i], ctx.kept_bytes[i], JNI_ABORT);
        (*env)->DeleteLocalRef(env, ctx.kept_arrays[i]);
    }
    return matched ? JNI_TRUE : JNI_FALSE;
}

/* Which of a registered type's getters answers a filter first
 * (zzdds_set_type_field_access). */
JNIEXPORT jint JNICALL Java_io_zzdds_runtime_ZzddsRuntime_setTypeFieldAccess(
    JNIEnv *env, jclass self_cls, jobject participant, jstring typeName, jint access)
{
    (void)self_cls;
    static zzdds_java_class_cache type_check_cache = {0};
    if (!zzdds_java_require_non_null(env, participant, "participant")) return DDS_RETCODE_BAD_PARAMETER;
    if (!zzdds_java_require_instance_of(env, participant, &type_check_cache, "io/zzdds/dcps/DomainParticipantImpl", "participant")) return DDS_RETCODE_BAD_PARAMETER;
    if (!zzdds_java_require_non_null(env, (jobject)typeName, "typeName")) return DDS_RETCODE_BAD_PARAMETER;
    void *p = zzdds_java_unbox(env, participant);
    char *type_name_c = zidl_java_to_utf8(env, typeName, malloc);
    if (type_name_c == NULL) return DDS_RETCODE_OUT_OF_RESOURCES;
    DDS_ReturnCode_t rc = zzdds_set_type_field_access(p, type_name_c, (int)access);
    free(type_name_c);
    return rc;
}

/* A ContentFilteredTopic's filter over serialized samples (zzdds_cdr_filter),
 * as a handle, or 0. The caller deletes it, before the participant. */
JNIEXPORT jlong JNICALL Java_io_zzdds_runtime_ZzddsRuntime_cdrFilterCreate(
    JNIEnv *env, jclass self_cls, jobject cft)
{
    (void)self_cls;
    static zzdds_java_class_cache type_check_cache = {0};
    if (!zzdds_java_require_non_null(env, cft, "cft")) return 0;
    if (!zzdds_java_require_instance_of(env, cft, &type_check_cache, "io/zzdds/dcps/ContentFilteredTopicImpl", "cft")) return 0;
    return (jlong)(intptr_t)zzdds_cdr_filter_create(zzdds_java_unbox(env, cft));
}

/* Whether the filter's reader would deliver the sample in the direct buffer
 * payload[0..length], read where it is. */
JNIEXPORT jboolean JNICALL Java_io_zzdds_runtime_ZzddsRuntime_cdrFilterMatch(
    JNIEnv *env, jclass self_cls, jlong filter, jobject payload, jint length)
{
    (void)self_cls;
    if (!zzdds_java_require_non_null(env, payload, "payload")) return JNI_FALSE;
    const uint8_t *bytes = (const uint8_t *)(*env)->GetDirectBufferAddress(env, payload);
    jlong capacity = (*env)->GetDirectBufferCapacity(env, payload);
    if (bytes == NULL || length < 0 || (jlong)length > capacity) {
        jclass iae = (*env)->FindClass(env, "java/lang/IllegalArgumentException");
        if (iae != NULL) (*env)->ThrowNew(env, iae, "payload must be a direct ByteBuffer holding length bytes");
        return JNI_FALSE;
    }
    return zzdds_cdr_filter_match((const zzdds_cdr_filter *)(intptr_t)filter, bytes, (size_t)length) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT void JNICALL Java_io_zzdds_runtime_ZzddsRuntime_cdrFilterDelete(
    JNIEnv *env, jclass self_cls, jlong filter)
{
    (void)env;
    (void)self_cls;
    zzdds_cdr_filter_delete((zzdds_cdr_filter *)(intptr_t)filter);
}

/* ── zzdds extension-view narrowing ─────────────────────────────────────
 * See ZzddsRuntime.asZzddsDataWriter's javadoc / include/zzdds_c.h's
 * DDS_DataWriter_as_zzdds_DataWriter. Boxes into io.zzdds.ext.DataWriterImpl
 * — cached jclass/jmethodID the same way asZzddsFactory() caches
 * DomainParticipantFactoryImpl's. */
JNIEXPORT jobject JNICALL Java_io_zzdds_runtime_ZzddsRuntime_asZzddsDataWriter(
    JNIEnv *env, jclass self_cls, jobject writer)
{
    (void)self_cls;
    static zzdds_java_class_cache type_check_cache = {0};
    if (!zzdds_java_require_non_null(env, writer, "writer")) return NULL;
    if (!zzdds_java_require_instance_of(env, writer, &type_check_cache, "io/zzdds/dcps/DataWriterImpl", "writer")) return NULL;
    DDS_DataWriter w = (DDS_DataWriter)zzdds_java_require_unboxed(env, writer, "writer");
    if (w == NULL) return NULL;
    zzdds_DataWriter zw = DDS_DataWriter_as_zzdds_DataWriter(w);

    static zzdds_java_class_cache cache = {0};
    if (!zzdds_java_get_or_cache_class(env, &cache, "io/zzdds/ext/DataWriterImpl")) return NULL;
    return (*env)->NewObject(env, cache.cls, cache.ctor, (jlong)(intptr_t)zw);
}

/* Same narrowing as asZzddsDataWriter above, for DomainParticipant (reaches
 * get_discovery_status and wait_discovery_ready). */
JNIEXPORT jobject JNICALL Java_io_zzdds_runtime_ZzddsRuntime_asZzddsParticipant(
    JNIEnv *env, jclass self_cls, jobject participant)
{
    (void)self_cls;
    static zzdds_java_class_cache type_check_cache = {0};
    if (!zzdds_java_require_non_null(env, participant, "participant")) return NULL;
    if (!zzdds_java_require_instance_of(env, participant, &type_check_cache, "io/zzdds/dcps/DomainParticipantImpl", "participant")) return NULL;
    DDS_DomainParticipant d = (DDS_DomainParticipant)zzdds_java_require_unboxed(env, participant, "participant");
    if (d == NULL) return NULL;
    zzdds_DomainParticipant zd = DDS_DomainParticipant_as_zzdds_DomainParticipant(d);

    static zzdds_java_class_cache cache = {0};
    if (!zzdds_java_get_or_cache_class(env, &cache, "io/zzdds/ext/DomainParticipantImpl")) return NULL;
    return (*env)->NewObject(env, cache.cls, cache.ctor, (jlong)(intptr_t)zd);
}

/* Same narrowing as asZzddsDataWriter above, for Publisher (reaches
 * create_datawriter_ex). */
JNIEXPORT jobject JNICALL Java_io_zzdds_runtime_ZzddsRuntime_asZzddsPublisher(
    JNIEnv *env, jclass self_cls, jobject publisher)
{
    (void)self_cls;
    static zzdds_java_class_cache type_check_cache = {0};
    if (!zzdds_java_require_non_null(env, publisher, "publisher")) return NULL;
    if (!zzdds_java_require_instance_of(env, publisher, &type_check_cache, "io/zzdds/dcps/PublisherImpl", "publisher")) return NULL;
    DDS_Publisher p = (DDS_Publisher)zzdds_java_require_unboxed(env, publisher, "publisher");
    if (p == NULL) return NULL;
    zzdds_Publisher zp = DDS_Publisher_as_zzdds_Publisher(p);

    static zzdds_java_class_cache cache = {0};
    if (!zzdds_java_get_or_cache_class(env, &cache, "io/zzdds/ext/PublisherImpl")) return NULL;
    return (*env)->NewObject(env, cache.cls, cache.ctor, (jlong)(intptr_t)zp);
}

/* Same narrowing as asZzddsDataWriter above, for Subscriber (reaches
 * create_datareader_ex). */
JNIEXPORT jobject JNICALL Java_io_zzdds_runtime_ZzddsRuntime_asZzddsSubscriber(
    JNIEnv *env, jclass self_cls, jobject subscriber)
{
    (void)self_cls;
    static zzdds_java_class_cache type_check_cache = {0};
    if (!zzdds_java_require_non_null(env, subscriber, "subscriber")) return NULL;
    if (!zzdds_java_require_instance_of(env, subscriber, &type_check_cache, "io/zzdds/dcps/SubscriberImpl", "subscriber")) return NULL;
    DDS_Subscriber s = (DDS_Subscriber)zzdds_java_require_unboxed(env, subscriber, "subscriber");
    if (s == NULL) return NULL;
    zzdds_Subscriber zs = DDS_Subscriber_as_zzdds_Subscriber(s);

    static zzdds_java_class_cache cache = {0};
    if (!zzdds_java_get_or_cache_class(env, &cache, "io/zzdds/ext/SubscriberImpl")) return NULL;
    return (*env)->NewObject(env, cache.cls, cache.ctor, (jlong)(intptr_t)zs);
}

/* Same narrowing as asZzddsDataWriter above, for ContentFilteredTopic
 * (reaches set_filter_expression). */
JNIEXPORT jobject JNICALL Java_io_zzdds_runtime_ZzddsRuntime_asZzddsContentFilteredTopic(
    JNIEnv *env, jclass self_cls, jobject cft)
{
    (void)self_cls;
    static zzdds_java_class_cache type_check_cache = {0};
    if (!zzdds_java_require_non_null(env, cft, "cft")) return NULL;
    if (!zzdds_java_require_instance_of(env, cft, &type_check_cache, "io/zzdds/dcps/ContentFilteredTopicImpl", "cft")) return NULL;
    DDS_ContentFilteredTopic c = (DDS_ContentFilteredTopic)zzdds_java_require_unboxed(env, cft, "cft");
    if (c == NULL) return NULL;
    zzdds_ContentFilteredTopic zc = DDS_ContentFilteredTopic_as_zzdds_ContentFilteredTopic(c);

    static zzdds_java_class_cache cache = {0};
    if (!zzdds_java_get_or_cache_class(env, &cache, "io/zzdds/ext/ContentFilteredTopicImpl")) return NULL;
    return (*env)->NewObject(env, cache.cls, cache.ctor, (jlong)(intptr_t)zc);
}

/* Mirrors zzdds_c.h's zzdds_process_configure_from_file -- a plain string-in,
 * retcode-out call, so (unlike create_participant_ex/get_default_participant_
 * config's DomainParticipantConfig struct parameter -- see CHANGELOG.md
 * (2026-08-20) for the ABI gap there) there is no struct-marshaling risk here. */
JNIEXPORT jint JNICALL Java_io_zzdds_runtime_ZzddsRuntime_configureFromFile(
    JNIEnv *env, jclass self_cls, jstring path)
{
    (void)self_cls;
    char *c_path = zzdds_java_require_utf8(env, path, "path");
    if (c_path == NULL) return (jint)DDS_RETCODE_BAD_PARAMETER;
    DDS_ReturnCode_t rc = zzdds_process_configure_from_file(c_path, NULL);
    free(c_path);
    return (jint)rc;
}

/* Same narrowing as asZzddsDataWriter above, for a factory boxed as the base
 * io/zzdds/dcps/DomainParticipantFactoryImpl view, such as get_instance()'s. */
JNIEXPORT jobject JNICALL Java_io_zzdds_runtime_ZzddsRuntime_asZzddsFactory(
    JNIEnv *env, jclass self_cls, jobject factory)
{
    (void)self_cls;
    static zzdds_java_class_cache type_check_cache = {0};
    static zzdds_java_class_cache cache = {0};
    if (!zzdds_java_require_non_null(env, factory, "factory")) return NULL;
    if (!zzdds_java_get_or_cache_class(env, &cache, "io/zzdds/ext/DomainParticipantFactoryImpl")) return NULL;
    /* A factory from the generated Zzdds.zzdds.DomainParticipantFactory.create()
     * is already the zzdds view. */
    if ((*env)->IsInstanceOf(env, factory, cache.cls)) return factory;
    if (!zzdds_java_require_instance_of(env, factory, &type_check_cache, "io/zzdds/dcps/DomainParticipantFactoryImpl", "factory")) return NULL;
    DDS_DomainParticipantFactory f = (DDS_DomainParticipantFactory)zzdds_java_require_unboxed(env, factory, "factory");
    if (f == NULL) return NULL;
    zzdds_DomainParticipantFactory zf = DDS_DomainParticipantFactory_as_zzdds_DomainParticipantFactory(f);
    return (*env)->NewObject(env, cache.cls, cache.ctor, (jlong)(intptr_t)zf);
}
