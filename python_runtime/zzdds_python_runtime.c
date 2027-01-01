/* Hand-written Py_LIMITED_API (Python 3.11+ abi3) runtime backing the zzdds
 * Python binding (zzdds.runtime and the zzdds plugin's Python
 * output). Python 3.11 abi3 provides Py_bf_getbuffer / Py_bf_releasebuffer so
 * WriterLoan and ReaderLoan export true zero-copy, ownership-tracked buffers.
 *
 * Compiled into _zzdds_py.abi3.so alongside the zidl-generated dcps_py.c
 * (with -DZIDL_PY_EXPORT_RUNTIME) and zzdds_py.c (with -DZIDL_PY_IMPORT_RUNTIME),
 * linked against libzzdds.
 */
#define Py_LIMITED_API 0x030B0000
#define PY_SSIZE_T_CLEAN
#include <Python.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
static long py_atomic_dec(volatile long *p) { return InterlockedDecrement(p); }
static void py_atomic_store_int(volatile long *p, long v) { InterlockedExchange(p, v); }
static long py_atomic_load_int(volatile long *p) { return InterlockedCompareExchange(p, 0, 0); }
#else
static long py_atomic_dec(volatile long *p) { return __atomic_sub_fetch(p, 1, __ATOMIC_ACQ_REL); }
static void py_atomic_store_int(volatile long *p, long v) { __atomic_store_n(p, v, __ATOMIC_RELEASE); }
static long py_atomic_load_int(volatile long *p) { return __atomic_load_n(p, __ATOMIC_ACQUIRE); }
#endif

#include "dcps.h"
#include "zzdds.h"
#include "zzdds_c.h"

/* Runtime functions exported by dcps_py.c (-DZIDL_PY_EXPORT_RUNTIME) and
 * method-registration hook exported by zzdds_py.c. */
extern int zidl_py_register_zzdds(PyObject *module);
extern int zidl_py_rt_can_enter(void);
extern PyObject *zidl_py_rt_handle_new(void *ptr);
extern void *zidl_py_rt_handle_ptr(PyObject *obj, int *is_retired_out);
extern PyObject *zidl_py_rt_box_in_callback(void *ptr, const char *tag);
extern PyObject *zidl_py_rt_new_struct(const char *qname);

/* ── Helpers ─────────────────────────────────────────────────────────────── */

static void *require_handle(PyObject *obj, const char *name, int *retired_out) {
    if (!obj || obj == Py_None) {
        PyErr_Format(PyExc_TypeError, "%s must not be None", name);
        return NULL;
    }
    int retired = 0;
    void *p = zidl_py_rt_handle_ptr(obj, &retired);
    if (retired_out) *retired_out = retired;
    if (retired) return NULL;
    if (!p) {
        PyErr_Format(PyExc_TypeError, "%s is not a valid zzdds entity handle", name);
        return NULL;
    }
    return p;
}

static int parse_bytes_arg(PyObject *obj, const uint8_t **ptr_out, Py_ssize_t *len_out, const char *name) {
    if (PyBytes_Check(obj)) {
        *ptr_out = (const uint8_t *)PyBytes_AsString(obj);
        *len_out = PyBytes_Size(obj);
        return 0;
    }
    if (PyByteArray_Check(obj)) {
        *ptr_out = (const uint8_t *)PyByteArray_AsString(obj);
        *len_out = PyByteArray_Size(obj);
        return 0;
    }
    PyErr_Format(PyExc_TypeError, "%s must be bytes or bytearray", name);
    return -1;
}

/* Snapshot mutable bytearray inputs to an immutable PyBytes before releasing
 * the GIL, and validate that the length fits in uint32_t for the C ABI. */
static int parse_bytes_for_nogil(
    PyObject *obj,
    const uint8_t **ptr_out,
    uint32_t *len_out,
    PyObject **pin_out,
    const char *name
) {
    *pin_out = NULL;
    if (PyBytes_Check(obj)) {
        Py_ssize_t n = PyBytes_Size(obj);
        if (n < 0 || (uint64_t)n > UINT32_MAX) {
            PyErr_Format(PyExc_OverflowError, "%s length exceeds uint32_t", name);
            return -1;
        }
        *ptr_out = (const uint8_t *)PyBytes_AsString(obj);
        *len_out = (uint32_t)n;
        return 0;
    }
    if (PyByteArray_Check(obj)) {
        Py_ssize_t n = PyByteArray_Size(obj);
        if (n < 0 || (uint64_t)n > UINT32_MAX) {
            PyErr_Format(PyExc_OverflowError, "%s length exceeds uint32_t", name);
            return -1;
        }
        PyObject *snap = PyBytes_FromStringAndSize(PyByteArray_AsString(obj), n);
        if (!snap) return -1;
        *pin_out = snap;
        *ptr_out = (const uint8_t *)PyBytes_AsString(snap);
        *len_out = (uint32_t)n;
        return 0;
    }
    PyErr_Format(PyExc_TypeError, "%s must be bytes or bytearray", name);
    return -1;
}

static int copy_key_hash16(PyObject *obj, uint8_t out[16]) {
    memset(out, 0, 16);
    if (!obj || obj == Py_None) return 0;
    const uint8_t *p = NULL;
    Py_ssize_t n = 0;
    if (parse_bytes_arg(obj, &p, &n, "key_hash") < 0) return -1;
    if (n > 16) {
        PyErr_SetString(PyExc_ValueError, "key_hash must be at most 16 bytes");
        return -1;
    }
    if (n > 0 && p) memcpy(out, p, (size_t)n);
    return 0;
}

static PyObject *box_entity_pair(void *ptr, const char *tag) {
    if (!ptr) Py_RETURN_NONE;
    PyObject *h = zidl_py_rt_handle_new(ptr);
    if (!h || h == Py_None) return h;
    PyObject *t = PyUnicode_FromString(tag);
    if (!t) { Py_DECREF(h); return NULL; }
    PyObject *pair = PyTuple_New(2);
    if (!pair) { Py_DECREF(h); Py_DECREF(t); return NULL; }
    PyTuple_SetItem(pair, 0, h);
    PyTuple_SetItem(pair, 1, t);
    return pair;
}

/* ── TypeSupport registration callbacks ──────────────────────────────────── */

typedef struct py_ts_ctx {
    volatile long refs;
    volatile long deinit_called;
    PyObject *type_cls;
    PyObject *process_fn;
    PyObject *get_field_fn;
    PyObject *get_fields_fn;
    PyObject *project_key_fn;
} py_ts_ctx;

static void py_ts_ctx_release(py_ts_ctx *ctx) {
    if (!ctx) return;
    if (py_atomic_dec(&ctx->refs) != 0) return;
    if (zidl_py_rt_can_enter()) {
        PyGILState_STATE gs = PyGILState_Ensure();
        Py_XDECREF(ctx->type_cls);
        Py_XDECREF(ctx->process_fn);
        Py_XDECREF(ctx->get_field_fn);
        Py_XDECREF(ctx->get_fields_fn);
        Py_XDECREF(ctx->project_key_fn);
        PyGILState_Release(gs);
    }
    free(ctx);
}

static void py_ts_ctx_deinit(void *raw) {
    if (!raw) return;
    py_ts_ctx *ctx = (py_ts_ctx *)raw;
    py_atomic_store_int(&ctx->deinit_called, 1);
    py_ts_ctx_release(ctx);
}

static int py_ts_process_sample(void *raw, const uint8_t *payload, size_t len, int key_only, uint8_t hash_out[16]) {
    py_ts_ctx *ctx = (py_ts_ctx *)raw;
    if (!ctx || !ctx->process_fn || !zidl_py_rt_can_enter()) return -1;
    PyGILState_STATE gs = PyGILState_Ensure();
    int rc = -1;
    PyObject *b = PyBytes_FromStringAndSize(payload ? (const char *)payload : "", (Py_ssize_t)len);
    if (b) {
        PyObject *ko = PyBool_FromLong(key_only ? 1 : 0);
        if (ko) {
            PyObject *res = PyObject_CallFunctionObjArgs(ctx->process_fn, b, ko, NULL);
            Py_DECREF(ko);
            if (res) {
                if (PyBytes_Check(res) && PyBytes_Size(res) == 16) {
                    memcpy(hash_out, PyBytes_AsString(res), 16);
                    rc = 0;
                }
                Py_DECREF(res);
            } else {
                PyErr_Clear();
            }
        }
        Py_DECREF(b);
    } else {
        PyErr_Clear();
    }
    PyGILState_Release(gs);
    return rc;
}

static bool py_fill_filter_value(PyObject *val, zzdds_filter_value *out, uint8_t *scratch, size_t scratch_len) {
    if (!val || val == Py_None) return false;
    if (PyBool_Check(val)) {
        out->kind = 1;
        out->i = (val == Py_True) ? 1 : 0;
        return true;
    }
    if (PyLong_Check(val)) {
        long long v = PyLong_AsLongLong(val);
        if (!PyErr_Occurred()) {
            out->kind = 1;
            out->i = (int64_t)v;
            return true;
        }
        if (PyErr_ExceptionMatches(PyExc_OverflowError)) {
            PyErr_Clear();
            unsigned long long u = PyLong_AsUnsignedLongLong(val);
            if (!PyErr_Occurred()) {
                out->kind = 2;
                out->u = (uint64_t)u;
                return true;
            }
        }
        PyErr_Clear();
        return false;
    }
    if (PyFloat_Check(val)) {
        double d = PyFloat_AsDouble(val);
        if (PyErr_Occurred()) { PyErr_Clear(); return false; }
        out->kind = 4;
        out->f = d;
        return true;
    }
    if (PyUnicode_Check(val)) {
        Py_ssize_t slen = 0;
        const char *s = PyUnicode_AsUTF8AndSize(val, &slen);
        if (!s || slen < 0) { PyErr_Clear(); return false; }
        if (scratch) {
            if ((size_t)slen > scratch_len) return false;
            if (slen > 0) memcpy(scratch, s, (size_t)slen);
            out->kind = 0;
            out->s_ptr = scratch;
            out->s_len = (size_t)slen;
            return true;
        }
        out->kind = 0;
        out->s_ptr = (const uint8_t *)s;
        out->s_len = (size_t)slen;
        return true;
    }
    if (PyBytes_Check(val) && PyBytes_Size(val) == 16) {
        static PyObject *f128_cls = NULL;
        if (!f128_cls) {
            PyObject *mod = PyImport_ImportModule("zidl_cdr");
            if (mod) {
                f128_cls = PyObject_GetAttrString(mod, "Float128");
                Py_DECREF(mod);
            }
            if (!f128_cls) PyErr_Clear();
        }
        if (f128_cls) {
            int is_f128 = PyObject_IsInstance(val, f128_cls);
            if (is_f128 == 1) {
                const char *raw = PyBytes_AsString(val);
                if (!raw) { PyErr_Clear(); return false; }
                memcpy(out->f128_bytes, raw, 16);
                out->kind = 5;
                return true;
            }
            if (is_f128 < 0) PyErr_Clear();
        }
    }
    return false;
}

static bool py_ts_get_field(
    void *raw,
    const uint8_t *payload, size_t payload_len,
    const char *field, size_t field_len,
    zzdds_filter_value *out,
    uint8_t *scratch, size_t scratch_len
) {
    py_ts_ctx *ctx = (py_ts_ctx *)raw;
    if (!ctx || !ctx->get_field_fn || !zidl_py_rt_can_enter()) return false;
    PyGILState_STATE gs = PyGILState_Ensure();
    bool ok = false;
    PyObject *b = PyBytes_FromStringAndSize(payload ? (const char *)payload : "", (Py_ssize_t)payload_len);
    PyObject *f = PyUnicode_FromStringAndSize(field ? field : "", (Py_ssize_t)field_len);
    if (b && f) {
        PyObject *res = PyObject_CallFunctionObjArgs(ctx->get_field_fn, b, f, NULL);
        if (res) {
            ok = py_fill_filter_value(res, out, scratch, scratch_len);
            Py_DECREF(res);
        } else {
            PyErr_Clear();
        }
    } else {
        PyErr_Clear();
    }
    Py_XDECREF(b);
    Py_XDECREF(f);
    PyGILState_Release(gs);
    return ok;
}

static bool py_ts_get_fields(
    void *raw, const uint8_t *payload, size_t payload_len,
    zzdds_filter_field *fields, size_t count
) {
    py_ts_ctx *ctx = (py_ts_ctx *)raw;
    if (!ctx || !ctx->get_fields_fn || !zidl_py_rt_can_enter()) return false;
    PyGILState_STATE gs = PyGILState_Ensure();
    bool ok = false;
    PyObject *values = NULL;
    PyObject *names = PyTuple_New((Py_ssize_t)count);
    PyObject *data = PyBytes_FromStringAndSize(payload ? (const char *)payload : "", (Py_ssize_t)payload_len);
    if (!data || !names) goto done;
    for (size_t i = 0; i < count; ++i) {
        PyObject *name = PyUnicode_FromStringAndSize(fields[i].name, (Py_ssize_t)fields[i].name_len);
        if (!name || PyTuple_SetItem(names, (Py_ssize_t)i, name) < 0) goto done;
    }
    values = PyObject_CallFunctionObjArgs(ctx->get_fields_fn, data, names, NULL);
    if (!values || !PyTuple_Check(values) || PyTuple_Size(values) != (Py_ssize_t)count) goto done;
    for (size_t i = 0; i < count; ++i) {
        // Unavailable values stay MISSING. Each string has its own scratch buffer.
        zzdds_filter_field *f = &fields[i];
        py_fill_filter_value(PyTuple_GetItem(values, (Py_ssize_t)i), &f->value, f->scratch, f->scratch_len);
    }
    ok = true;
done:
    Py_XDECREF(values);
    Py_XDECREF(names);
    Py_XDECREF(data);
    if (!ok) PyErr_Clear();
    PyGILState_Release(gs);
    return ok;
}

typedef struct py_proj_ctx {
    PyObject *project_key_fn;
} py_proj_ctx;

static void py_proj_ctx_deinit(void *raw) {
    if (!raw) return;
    py_proj_ctx *ctx = (py_proj_ctx *)raw;
    if (zidl_py_rt_can_enter()) {
        PyGILState_STATE gs = PyGILState_Ensure();
        Py_XDECREF(ctx->project_key_fn);
        PyGILState_Release(gs);
    }
    free(ctx);
}

static DDS_ReturnCode_t py_project_key(
    void *raw,
    const uint8_t *sample, size_t sample_len,
    uint8_t *out, size_t out_size,
    size_t *out_len
) {
    py_proj_ctx *ctx = (py_proj_ctx *)raw;
    if (!ctx || !ctx->project_key_fn || !out_len || !zidl_py_rt_can_enter()) return DDS_RETCODE_ERROR;
    PyGILState_STATE gs = PyGILState_Ensure();
    DDS_ReturnCode_t rc = DDS_RETCODE_ERROR;
    PyObject *b = PyBytes_FromStringAndSize(sample ? (const char *)sample : "", (Py_ssize_t)sample_len);
    if (b) {
        PyObject *res = PyObject_CallFunctionObjArgs(ctx->project_key_fn, b, NULL);
        Py_DECREF(b);
        if (res) {
            if (PyBytes_Check(res)) {
                Py_ssize_t n = PyBytes_Size(res);
                *out_len = (size_t)n;
                if ((size_t)n > out_size) {
                    rc = DDS_RETCODE_PRECONDITION_NOT_MET;
                } else {
                    if (n > 0 && out) memcpy(out, PyBytes_AsString(res), (size_t)n);
                    rc = DDS_RETCODE_OK;
                }
            }
            Py_DECREF(res);
        } else {
            PyErr_Clear();
        }
    } else {
        PyErr_Clear();
    }
    PyGILState_Release(gs);
    return rc;
}

static PyObject *get_optional_attr(PyObject *obj, const char *name) {
    PyObject *attr = PyObject_GetAttrString(obj, name);
    if (!attr) PyErr_Clear();
    return attr;
}

static void maybe_install_key_projection(DDS_DomainParticipant dp, const char *type_name, PyObject *type_cls) {
    PyObject *has_key_obj = get_optional_attr(type_cls, "HAS_KEY");
    int has_key = has_key_obj ? PyObject_IsTrue(has_key_obj) : 0;
    Py_XDECREF(has_key_obj);
    if (has_key < 0) {
        PyErr_Clear();
        return;
    }
    if (has_key == 0) return;

    PyObject *proj_fn = get_optional_attr(type_cls, "project_key_from_cdr");
    if (!proj_fn) return;
    py_proj_ctx *pctx = (py_proj_ctx *)malloc(sizeof(py_proj_ctx));
    if (!pctx) { Py_DECREF(proj_fn); return; }
    pctx->project_key_fn = proj_fn;
    DDS_ReturnCode_t prc;
    Py_BEGIN_ALLOW_THREADS
    prc = zzdds_set_key_projection(dp, type_name, py_project_key, pctx, py_proj_ctx_deinit);
    Py_END_ALLOW_THREADS
    if (prc != DDS_RETCODE_OK) {
        py_proj_ctx_deinit(pctx);
    }
}

/* Copies a type's XTypes metadata, as zidl generates it, into the
 * participant (zzdds_register_type_metadata). */
static PyObject *rt_register_type_metadata(PyObject *mod, PyObject *args) {
    (void)mod;
    PyObject *py_dp = NULL;
    const char *type_name = NULL;
    const char *ti = NULL, *to = NULL;
    Py_ssize_t ti_len = 0, to_len = 0;
    if (!PyArg_ParseTuple(args, "Osy#y#", &py_dp, &type_name, &ti, &ti_len, &to, &to_len)) return NULL;
    int retired = 0;
    DDS_DomainParticipant dp = (DDS_DomainParticipant)require_handle(py_dp, "participant", &retired);
    if (retired) return PyLong_FromLong(DDS_RETCODE_ALREADY_DELETED);
    if (!dp) return NULL;
    DDS_ReturnCode_t rc;
    Py_BEGIN_ALLOW_THREADS
    rc = zzdds_register_type_metadata(dp, type_name, (const uint8_t *)ti, (size_t)ti_len, (const uint8_t *)to, (size_t)to_len);
    Py_END_ALLOW_THREADS
    return PyLong_FromLong(rc);
}

/* Registers `type_cls` (a generated TypeSupport class) on the participant:
 * each received sample, or a lifecycle sample's key, goes through its
 * `process_sample_from_cdr(payload, key_only)`, which returns the 16-byte key
 * hash or raises to reject the sample. */
static PyObject *rt_register_type_support(PyObject *mod, PyObject *args) {
    (void)mod;
    PyObject *py_dp = NULL;
    const char *type_name = NULL;
    PyObject *type_cls = NULL;
    if (!PyArg_ParseTuple(args, "OsO", &py_dp, &type_name, &type_cls)) return NULL;
    int retired = 0;
    DDS_DomainParticipant dp = (DDS_DomainParticipant)require_handle(py_dp, "participant", &retired);
    if (retired) return PyLong_FromLong(DDS_RETCODE_ALREADY_DELETED);
    if (!dp) return NULL;

    PyObject *process_fn = PyObject_GetAttrString(type_cls, "process_sample_from_cdr");
    if (!process_fn) return NULL;

    PyObject *has_key_obj = get_optional_attr(type_cls, "HAS_KEY");
    int has_key = has_key_obj ? PyObject_IsTrue(has_key_obj) : 0;
    Py_XDECREF(has_key_obj);
    if (has_key < 0) { Py_DECREF(process_fn); return NULL; }

    py_ts_ctx *ctx = (py_ts_ctx *)calloc(1, sizeof(py_ts_ctx));
    if (!ctx) { Py_DECREF(process_fn); return PyErr_NoMemory(); }
    ctx->refs = 2; /* 1 for native registration + 1 local guard ref */
    ctx->deinit_called = 0;
    Py_INCREF(type_cls);
    ctx->type_cls = type_cls;
    ctx->process_fn = process_fn;
    ctx->get_field_fn = get_optional_attr(type_cls, "get_field_from_cdr");
    ctx->get_fields_fn = get_optional_attr(type_cls, "get_fields_from_cdr");
    bool batch = ctx->get_fields_fn && PyCallable_Check(ctx->get_fields_fn);

    int rc = 0;
    Py_BEGIN_ALLOW_THREADS
    rc = zzdds_register_type_support_checked_ctx_batch(
        dp,
        type_name,
        py_ts_process_sample,
        has_key ? 1 : 0,
        ctx->get_field_fn ? py_ts_get_field : NULL,
        batch ? py_ts_get_fields : NULL,
        ctx,
        py_ts_ctx_deinit
    );
    Py_END_ALLOW_THREADS
    if (rc != DDS_RETCODE_OK) {
        if (!py_atomic_load_int(&ctx->deinit_called)) {
            py_ts_ctx_release(ctx); /* release unused native ref */
        }
        py_ts_ctx_release(ctx); /* release local guard ref */
        return PyLong_FromLong(rc);
    }
    py_ts_ctx_release(ctx); /* release local guard ref; participant owns remaining ref */
    maybe_install_key_projection(dp, type_name, type_cls);
    /* Python's generated getters are slower than reading the type's
     * TypeObjects in every filter benchmark, so auto reads through them. */
    (void)zzdds_set_type_field_access_auto(dp, type_name, ZZDDS_FIELD_ACCESS_DYNAMIC);
    return PyLong_FromLong(rc);
}

/* ── Writer raw / loaned operations ──────────────────────────────────────── */

enum {
    LOAN_INACTIVE = 0,
    LOAN_ACTIVE = 1,
    LOAN_BUSY = 2,
    LOAN_DEFERRED_RETURN = 3
};

typedef struct PyWriterLoan {
    PyObject_HEAD
    PyObject *writer_obj;
    DDS_DataWriter writer_ptr;
    DDS_OctetSeq seq;
    int state;
    Py_ssize_t export_count;
} PyWriterLoan;

static PyObject *g_writer_loan_type = NULL;

static void writer_loan_return_native(PyWriterLoan *l) {
    int retired = 0;
    DDS_DataWriter w = (DDS_DataWriter)zidl_py_rt_handle_ptr(l->writer_obj, &retired);
    if (retired || !w) {
        l->state = LOAN_INACTIVE;
        return;
    }
    l->state = LOAN_BUSY;
    Py_BEGIN_ALLOW_THREADS
    (void)DDS_DataWriter_return_loan_raw(w, &l->seq);
    Py_END_ALLOW_THREADS
    l->state = LOAN_INACTIVE;
}

static int writer_loan_getbuffer(PyObject *self_obj, Py_buffer *view, int flags) {
    PyWriterLoan *l = (PyWriterLoan *)self_obj;
    if (l->state != LOAN_ACTIVE || !l->seq._buffer) {
        PyErr_SetString(PyExc_ValueError, "WriterLoan is no longer active");
        return -1;
    }
    if (PyBuffer_FillInfo(view, self_obj, l->seq._buffer, (Py_ssize_t)l->seq._length, 0, flags) < 0) {
        return -1;
    }
    l->export_count++;
    return 0;
}

static void writer_loan_releasebuffer(PyObject *self_obj, Py_buffer *view) {
    (void)view;
    PyWriterLoan *l = (PyWriterLoan *)self_obj;
    if (l->export_count > 0) l->export_count--;
    if (l->export_count == 0 && l->state == LOAN_DEFERRED_RETURN) {
        writer_loan_return_native(l);
    }
}

static void writer_loan_dealloc(PyObject *self_obj) {
    PyWriterLoan *l = (PyWriterLoan *)self_obj;
    if ((l->state == LOAN_ACTIVE || l->state == LOAN_DEFERRED_RETURN) && l->writer_ptr) {
        writer_loan_return_native(l);
    }
    Py_XDECREF(l->writer_obj);
    PyObject_Free(self_obj);
}

static PyObject *writer_loan_get_view(PyObject *self_obj, PyObject *args) {
    (void)args;
    PyWriterLoan *l = (PyWriterLoan *)self_obj;
    if (l->state != LOAN_ACTIVE || !l->seq._buffer) {
        PyErr_SetString(PyExc_ValueError, "WriterLoan is no longer active");
        return NULL;
    }
    return PyMemoryView_FromObject(self_obj);
}

static PyObject *writer_loan_get_size(PyObject *self_obj, PyObject *args) {
    (void)args;
    PyWriterLoan *l = (PyWriterLoan *)self_obj;
    return PyLong_FromUnsignedLong(l->state == LOAN_ACTIVE ? l->seq._length : 0);
}

static PyObject *writer_loan_publish(PyObject *self_obj, PyObject *args) {
    PyWriterLoan *l = (PyWriterLoan *)self_obj;
    PyObject *py_kh = NULL;
    unsigned long long handle = 0;
    int kind = 0;
    int sec = -1;
    unsigned int nanosec = 0xFFFFFFFFu;
    if (!PyArg_ParseTuple(args, "O|KiiI", &py_kh, &handle, &kind, &sec, &nanosec)) return NULL;
    uint8_t kh[16];
    if (copy_key_hash16(py_kh, kh) < 0) return NULL;
    if (l->export_count > 0) {
        PyErr_SetString(PyExc_BufferError, "cannot publish WriterLoan while exported views are active");
        return NULL;
    }
    if (l->state != LOAN_ACTIVE) return PyLong_FromLong(DDS_RETCODE_PRECONDITION_NOT_MET);
    int retired = 0;
    DDS_DataWriter w = (DDS_DataWriter)zidl_py_rt_handle_ptr(l->writer_obj, &retired);
    if (retired || !w) { l->state = LOAN_INACTIVE; return PyLong_FromLong(DDS_RETCODE_ALREADY_DELETED); }

    DDS_OctetSeq kh_seq = { ._maximum = 16, ._length = 16, ._buffer = kh, ._release = false };
    DDS_Time_t ts = { .sec = (int32_t)sec, .nanosec = (uint32_t)nanosec };
    l->state = LOAN_BUSY;
    DDS_ReturnCode_t rc;
    Py_BEGIN_ALLOW_THREADS
    rc = DDS_DataWriter_publish_loan_raw(w, &l->seq, &kh_seq, (DDS_InstanceHandle_t)handle, (DDS_WriteKind)kind, &ts);
    Py_END_ALLOW_THREADS
    /* publish_loan_raw zeros seq._buffer once it takes ownership of the loan;
     * if it rejected the call early without consuming seq, keep the loan active
     * so the caller (or context manager / dealloc) can retry or cancel it. */
    l->state = (l->seq._buffer == NULL) ? LOAN_INACTIVE : LOAN_ACTIVE;
    return PyLong_FromLong(rc);
}

static PyObject *writer_loan_return(PyObject *self_obj, PyObject *args) {
    (void)args;
    PyWriterLoan *l = (PyWriterLoan *)self_obj;
    if (l->state == LOAN_INACTIVE || l->state == LOAN_DEFERRED_RETURN) return PyLong_FromLong(DDS_RETCODE_OK);
    if (l->state == LOAN_BUSY) return PyLong_FromLong(DDS_RETCODE_PRECONDITION_NOT_MET);
    if (l->export_count > 0) {
        /* Defer native return until the last exported memoryview/slice releases. */
        l->state = LOAN_DEFERRED_RETURN;
        return PyLong_FromLong(DDS_RETCODE_OK);
    }
    int retired = 0;
    DDS_DataWriter w = (DDS_DataWriter)zidl_py_rt_handle_ptr(l->writer_obj, &retired);
    if (retired || !w) { l->state = LOAN_INACTIVE; return PyLong_FromLong(DDS_RETCODE_ALREADY_DELETED); }
    l->state = LOAN_BUSY;
    DDS_ReturnCode_t rc;
    Py_BEGIN_ALLOW_THREADS
    rc = DDS_DataWriter_return_loan_raw(w, &l->seq);
    Py_END_ALLOW_THREADS
    l->state = (rc == DDS_RETCODE_OK || l->seq._buffer == NULL) ? LOAN_INACTIVE : LOAN_ACTIVE;
    return PyLong_FromLong(rc);
}

static PyObject *writer_loan_enter(PyObject *self_obj, PyObject *args) {
    (void)args;
    Py_INCREF(self_obj);
    return self_obj;
}

static PyObject *writer_loan_exit(PyObject *self_obj, PyObject *args) {
    (void)args;
    PyObject *r = writer_loan_return(self_obj, NULL);
    Py_XDECREF(r);
    Py_RETURN_NONE;
}

static PyMethodDef g_writer_loan_methods[] = {
    {"view", writer_loan_get_view, METH_NOARGS, NULL},
    {"size", writer_loan_get_size, METH_NOARGS, NULL},
    {"publish", writer_loan_publish, METH_VARARGS, NULL},
    {"return_loan", writer_loan_return, METH_NOARGS, NULL},
    {"__enter__", writer_loan_enter, METH_NOARGS, NULL},
    {"__exit__", writer_loan_exit, METH_VARARGS, NULL},
    {NULL, NULL, 0, NULL}
};

static PyType_Slot g_writer_loan_slots[] = {
    {Py_tp_dealloc, (void *)writer_loan_dealloc},
    {Py_tp_methods, g_writer_loan_methods},
    {Py_bf_getbuffer, (void *)writer_loan_getbuffer},
    {Py_bf_releasebuffer, (void *)writer_loan_releasebuffer},
    {0, NULL}
};

static PyType_Spec g_writer_loan_spec = {
    "zzdds._zzdds_py.WriterLoan",
    sizeof(PyWriterLoan),
    0,
    Py_TPFLAGS_DEFAULT,
    g_writer_loan_slots
};

static PyObject *rt_loan_raw(PyObject *mod, PyObject *args) {
    (void)mod;
    PyObject *py_writer = NULL;
    unsigned int size = 0;
    if (!PyArg_ParseTuple(args, "OI", &py_writer, &size)) return NULL;
    int retired = 0;
    DDS_DataWriter w = (DDS_DataWriter)require_handle(py_writer, "writer", &retired);
    if (retired) return Py_BuildValue("(iO)", (int)DDS_RETCODE_ALREADY_DELETED, Py_None);
    if (!w) return NULL;

    DDS_OctetSeq seq;
    memset(&seq, 0, sizeof(seq));
    DDS_ReturnCode_t rc;
    Py_BEGIN_ALLOW_THREADS
    rc = DDS_DataWriter_loan_raw(w, (uint32_t)size, &seq);
    Py_END_ALLOW_THREADS
    if (rc != DDS_RETCODE_OK) {
        return Py_BuildValue("(iO)", (int)rc, Py_None);
    }
    PyWriterLoan *loan = PyObject_New(PyWriterLoan, (PyTypeObject *)g_writer_loan_type);
    if (!loan) {
        Py_BEGIN_ALLOW_THREADS
        (void)DDS_DataWriter_return_loan_raw(w, &seq);
        Py_END_ALLOW_THREADS
        return NULL;
    }
    Py_INCREF(py_writer);
    loan->writer_obj = py_writer;
    loan->writer_ptr = w;
    loan->seq = seq;
    loan->state = LOAN_ACTIVE;
    loan->export_count = 0;
    PyObject *rc_obj = PyLong_FromLong(rc);
    if (!rc_obj) { Py_DECREF(loan); return NULL; }
    PyObject *tup = PyTuple_New(2);
    if (!tup) { Py_DECREF(rc_obj); Py_DECREF(loan); return NULL; }
    PyTuple_SetItem(tup, 0, rc_obj);
    PyTuple_SetItem(tup, 1, (PyObject *)loan);
    return tup;
}

static PyObject *rt_write_via_loan(PyObject *mod, PyObject *args) {
    (void)mod;
    PyObject *py_writer = NULL;
    PyObject *py_payload = NULL;
    PyObject *py_kh = NULL;
    unsigned long long handle = 0;
    int kind = 0;
    int sec = -1;
    unsigned int nanosec = 0xFFFFFFFFu;
    if (!PyArg_ParseTuple(args, "OOOKiiI", &py_writer, &py_payload, &py_kh, &handle, &kind, &sec, &nanosec)) return NULL;
    int retired = 0;
    DDS_DataWriter w = (DDS_DataWriter)require_handle(py_writer, "writer", &retired);
    if (retired) return PyLong_FromLong(DDS_RETCODE_ALREADY_DELETED);
    if (!w) return NULL;

    const uint8_t *payload_ptr = NULL;
    uint32_t payload_len = 0;
    PyObject *payload_pin = NULL;
    if (parse_bytes_for_nogil(py_payload, &payload_ptr, &payload_len, &payload_pin, "payload") < 0) return NULL;
    uint8_t kh[16];
    if (copy_key_hash16(py_kh, kh) < 0) { Py_XDECREF(payload_pin); return NULL; }

    DDS_OctetSeq seq;
    memset(&seq, 0, sizeof(seq));
    DDS_OctetSeq kh_seq = { ._maximum = 16, ._length = 16, ._buffer = kh, ._release = false };
    DDS_Time_t ts = { .sec = (int32_t)sec, .nanosec = (uint32_t)nanosec };
    DDS_ReturnCode_t rc;
    Py_BEGIN_ALLOW_THREADS
    rc = DDS_DataWriter_loan_raw(w, payload_len, &seq);
    if (rc == DDS_RETCODE_OK) {
        if (payload_len > 0 && seq._buffer) memcpy(seq._buffer, payload_ptr, (size_t)payload_len);
        rc = DDS_DataWriter_publish_loan_raw(w, &seq, &kh_seq, (DDS_InstanceHandle_t)handle, (DDS_WriteKind)kind, &ts);
        if (rc != DDS_RETCODE_OK && seq._buffer != NULL) {
            (void)DDS_DataWriter_return_loan_raw(w, &seq);
        }
    }
    Py_END_ALLOW_THREADS
    Py_XDECREF(payload_pin);
    return PyLong_FromLong(rc);
}

static PyObject *rt_write_raw(PyObject *mod, PyObject *args) {
    (void)mod;
    PyObject *py_writer = NULL;
    PyObject *py_kh = NULL;
    unsigned long long handle = 0;
    PyObject *py_payload = NULL;
    int kind = 0;
    int sec = -1;
    unsigned int nanosec = 0xFFFFFFFFu;
    if (!PyArg_ParseTuple(args, "OOKOiiI", &py_writer, &py_kh, &handle, &py_payload, &kind, &sec, &nanosec)) return NULL;
    int retired = 0;
    DDS_DataWriter w = (DDS_DataWriter)require_handle(py_writer, "writer", &retired);
    if (retired) return PyLong_FromLong(DDS_RETCODE_ALREADY_DELETED);
    if (!w) return NULL;

    const uint8_t *payload_ptr = NULL;
    uint32_t payload_len = 0;
    PyObject *payload_pin = NULL;
    if (parse_bytes_for_nogil(py_payload, &payload_ptr, &payload_len, &payload_pin, "payload") < 0) return NULL;
    uint8_t kh[16];
    if (copy_key_hash16(py_kh, kh) < 0) { Py_XDECREF(payload_pin); return NULL; }

    DDS_OctetSeq kh_seq = { ._maximum = 16, ._length = 16, ._buffer = kh, ._release = false };
    DDS_OctetSeq pl_seq = { ._maximum = payload_len, ._length = payload_len, ._buffer = (uint8_t *)payload_ptr, ._release = false };
    DDS_Time_t ts = { .sec = (int32_t)sec, .nanosec = (uint32_t)nanosec };
    DDS_ReturnCode_t rc;
    Py_BEGIN_ALLOW_THREADS
    rc = DDS_DataWriter_write_raw(w, &kh_seq, (DDS_InstanceHandle_t)handle, &pl_seq, (DDS_WriteKind)kind, &ts);
    Py_END_ALLOW_THREADS
    Py_XDECREF(payload_pin);
    return PyLong_FromLong(rc);
}

static PyObject *rt_register_instance_raw(PyObject *mod, PyObject *args) {
    (void)mod;
    PyObject *py_writer = NULL;
    PyObject *py_kh = NULL;
    PyObject *py_kcdr = Py_None;
    if (!PyArg_ParseTuple(args, "OO|O", &py_writer, &py_kh, &py_kcdr)) return NULL;
    int retired = 0;
    DDS_DataWriter w = (DDS_DataWriter)require_handle(py_writer, "writer", &retired);
    if (retired) return PyLong_FromUnsignedLongLong(0);
    if (!w) return NULL;
    uint8_t kh[16];
    if (copy_key_hash16(py_kh, kh) < 0) return NULL;
    const uint8_t *kcdr = NULL;
    uint32_t klen = 0;
    PyObject *kcdr_pin = NULL;
    if (py_kcdr && py_kcdr != Py_None) {
        if (parse_bytes_for_nogil(py_kcdr, &kcdr, &klen, &kcdr_pin, "key_cdr") < 0) return NULL;
    }
    DDS_InstanceHandle_t h;
    Py_BEGIN_ALLOW_THREADS
    h = zzdds_register_instance_raw(w, kh, kcdr, (size_t)klen);
    Py_END_ALLOW_THREADS
    Py_XDECREF(kcdr_pin);
    return PyLong_FromUnsignedLongLong((unsigned long long)h);
}

static PyObject *rt_get_key_value_common(void *entity, int is_writer, DDS_InstanceHandle_t handle) {
    size_t len = 0;
    int key_only = 0;
    DDS_ReturnCode_t rc;
    Py_BEGIN_ALLOW_THREADS
    rc = is_writer
        ? zzdds_get_key_value_writer((DDS_DataWriter)entity, handle, NULL, 0, &len, &key_only)
        : zzdds_get_key_value_reader((DDS_DataReader)entity, handle, NULL, 0, &len, &key_only);
    Py_END_ALLOW_THREADS
    if (rc == DDS_RETCODE_OK && len == 0) {
        return Py_BuildValue("(iy#O)", (int)rc, "", (Py_ssize_t)0, key_only ? Py_True : Py_False);
    }
    if (rc != DDS_RETCODE_PRECONDITION_NOT_MET && rc != DDS_RETCODE_OK) {
        return Py_BuildValue("(iy#O)", (int)rc, "", (Py_ssize_t)0, Py_False);
    }
    for (int attempt = 0; attempt < 2; attempt++) {
        uint8_t *buf = (uint8_t *)malloc(len ? len : 1);
        if (!buf) return PyErr_NoMemory();
        size_t out_len = len;
        Py_BEGIN_ALLOW_THREADS
        rc = is_writer
            ? zzdds_get_key_value_writer((DDS_DataWriter)entity, handle, buf, len, &out_len, &key_only)
            : zzdds_get_key_value_reader((DDS_DataReader)entity, handle, buf, len, &out_len, &key_only);
        Py_END_ALLOW_THREADS
        if (rc == DDS_RETCODE_PRECONDITION_NOT_MET && out_len > len && attempt == 0) {
            free(buf);
            len = out_len;
            continue;
        }
        if (out_len > len) out_len = len;
        PyObject *res = (rc == DDS_RETCODE_OK)
            ? Py_BuildValue("(iy#O)", (int)rc, (const char *)buf, (Py_ssize_t)out_len, key_only ? Py_True : Py_False)
            : Py_BuildValue("(iy#O)", (int)rc, "", (Py_ssize_t)0, Py_False);
        free(buf);
        return res;
    }
    return Py_BuildValue("(iy#O)", (int)DDS_RETCODE_ERROR, "", (Py_ssize_t)0, Py_False);
}

static PyObject *rt_get_key_value_writer(PyObject *mod, PyObject *args) {
    (void)mod;
    PyObject *py_writer = NULL;
    unsigned long long handle = 0;
    if (!PyArg_ParseTuple(args, "OK", &py_writer, &handle)) return NULL;
    int retired = 0;
    DDS_DataWriter w = (DDS_DataWriter)require_handle(py_writer, "writer", &retired);
    if (retired) return Py_BuildValue("(iy#O)", (int)DDS_RETCODE_ALREADY_DELETED, "", (Py_ssize_t)0, Py_False);
    if (!w) return NULL;
    return rt_get_key_value_common(w, 1, (DDS_InstanceHandle_t)handle);
}

static PyObject *rt_lookup_instance_writer_raw(PyObject *mod, PyObject *args) {
    (void)mod;
    PyObject *py_writer = NULL;
    PyObject *py_kh = NULL;
    if (!PyArg_ParseTuple(args, "OO", &py_writer, &py_kh)) return NULL;
    int retired = 0;
    DDS_DataWriter w = (DDS_DataWriter)require_handle(py_writer, "writer", &retired);
    if (retired) return PyLong_FromUnsignedLongLong(0);
    if (!w) return NULL;
    uint8_t kh[16];
    if (copy_key_hash16(py_kh, kh) < 0) return NULL;
    DDS_InstanceHandle_t h;
    Py_BEGIN_ALLOW_THREADS
    h = zzdds_lookup_instance_writer(w, kh);
    Py_END_ALLOW_THREADS
    return PyLong_FromUnsignedLongLong((unsigned long long)h);
}

/* ── Reader raw / loaned operations ──────────────────────────────────────── */

typedef struct PyReaderLoan {
    PyObject_HEAD
    PyObject *reader_obj;
    DDS_DataReader reader_ptr;
    DDS_OctetSeqSeq payloads;
    DDS_OctetSeq key_hashes;
    DDS_SampleInfoSeq infos;
    int state;
    Py_ssize_t export_count;
} PyReaderLoan;

typedef struct PyReaderLoanView {
    PyObject_HEAD
    PyReaderLoan *loan;
    uint32_t index;
} PyReaderLoanView;

static PyObject *g_reader_loan_type = NULL;
static PyObject *g_reader_loan_view_type = NULL;

static void reader_loan_return_native(PyReaderLoan *l) {
    int retired = 0;
    DDS_DataReader r = (DDS_DataReader)zidl_py_rt_handle_ptr(l->reader_obj, &retired);
    if (retired || !r) {
        l->state = LOAN_INACTIVE;
        return;
    }
    l->state = LOAN_BUSY;
    Py_BEGIN_ALLOW_THREADS
    (void)DDS_DataReader_return_loan_raw(r, &l->payloads, &l->key_hashes, &l->infos);
    Py_END_ALLOW_THREADS
    l->state = LOAN_INACTIVE;
}

static void reader_loan_view_dealloc(PyObject *self_obj) {
    PyReaderLoanView *v = (PyReaderLoanView *)self_obj;
    Py_XDECREF((PyObject *)v->loan);
    PyObject_Free(self_obj);
}

static int reader_loan_view_getbuffer(PyObject *self_obj, Py_buffer *view, int flags) {
    static const char empty_buf[1] = {0};
    PyReaderLoanView *v = (PyReaderLoanView *)self_obj;
    if (!v->loan || v->loan->state != LOAN_ACTIVE || v->index >= v->loan->payloads._length) {
        PyErr_SetString(PyExc_ValueError, "ReaderLoan is no longer active");
        return -1;
    }
    const DDS_OctetSeq *p = &v->loan->payloads._buffer[v->index];
    void *ptr = (p->_buffer && p->_length > 0) ? (void *)p->_buffer : (void *)empty_buf;
    if (PyBuffer_FillInfo(view, self_obj, ptr, (Py_ssize_t)p->_length, 1, flags) < 0) {
        return -1;
    }
    v->loan->export_count++;
    return 0;
}

static void reader_loan_view_releasebuffer(PyObject *self_obj, Py_buffer *view) {
    (void)view;
    PyReaderLoanView *v = (PyReaderLoanView *)self_obj;
    if (!v->loan) return;
    if (v->loan->export_count > 0) v->loan->export_count--;
    if (v->loan->export_count == 0 && v->loan->state == LOAN_DEFERRED_RETURN) {
        reader_loan_return_native(v->loan);
    }
}

static PyType_Slot g_reader_loan_view_slots[] = {
    {Py_tp_dealloc, (void *)reader_loan_view_dealloc},
    {Py_bf_getbuffer, (void *)reader_loan_view_getbuffer},
    {Py_bf_releasebuffer, (void *)reader_loan_view_releasebuffer},
    {0, NULL}
};

static PyType_Spec g_reader_loan_view_spec = {
    "zzdds._zzdds_py.ReaderLoanView",
    sizeof(PyReaderLoanView),
    0,
    Py_TPFLAGS_DEFAULT,
    g_reader_loan_view_slots
};

static void reader_loan_dealloc(PyObject *self_obj) {
    PyReaderLoan *l = (PyReaderLoan *)self_obj;
    if ((l->state == LOAN_ACTIVE || l->state == LOAN_DEFERRED_RETURN) && l->reader_ptr) {
        reader_loan_return_native(l);
    }
    Py_XDECREF(l->reader_obj);
    PyObject_Free(self_obj);
}

static PyObject *reader_loan_get_count(PyObject *self_obj, void *closure) {
    (void)closure;
    PyReaderLoan *l = (PyReaderLoan *)self_obj;
    return PyLong_FromUnsignedLong(l->state == LOAN_ACTIVE ? l->payloads._length : 0);
}

static PyObject *reader_loan_payload(PyObject *self_obj, PyObject *args) {
    PyReaderLoan *l = (PyReaderLoan *)self_obj;
    Py_ssize_t idx = 0;
    if (!PyArg_ParseTuple(args, "n", &idx)) return NULL;
    if (l->state != LOAN_ACTIVE || idx < 0 || (uint64_t)idx >= (uint64_t)l->payloads._length) {
        PyErr_SetString(PyExc_IndexError, "ReaderLoan payload index out of range");
        return NULL;
    }
    const DDS_OctetSeq *p = &l->payloads._buffer[idx];
    return PyBytes_FromStringAndSize(p->_buffer ? (const char *)p->_buffer : "", (Py_ssize_t)p->_length);
}

static PyObject *reader_loan_payload_view(PyObject *self_obj, PyObject *args) {
    PyReaderLoan *l = (PyReaderLoan *)self_obj;
    Py_ssize_t idx = 0;
    if (!PyArg_ParseTuple(args, "n", &idx)) return NULL;
    if (l->state != LOAN_ACTIVE || idx < 0 || (uint64_t)idx >= (uint64_t)l->payloads._length) {
        PyErr_SetString(PyExc_IndexError, "ReaderLoan payload index out of range");
        return NULL;
    }
    PyReaderLoanView *v = PyObject_New(PyReaderLoanView, (PyTypeObject *)g_reader_loan_view_type);
    if (!v) return NULL;
    Py_INCREF((PyObject *)l);
    v->loan = l;
    v->index = (uint32_t)idx;
    PyObject *mv = PyMemoryView_FromObject((PyObject *)v);
    Py_DECREF(v);
    return mv;
}

static PyObject *reader_loan_key_hash(PyObject *self_obj, PyObject *args) {
    PyReaderLoan *l = (PyReaderLoan *)self_obj;
    Py_ssize_t idx = 0;
    if (!PyArg_ParseTuple(args, "n", &idx)) return NULL;
    if (l->state != LOAN_ACTIVE || idx < 0 || (uint64_t)idx >= (uint64_t)l->payloads._length) {
        PyErr_SetString(PyExc_IndexError, "ReaderLoan key_hash index out of range");
        return NULL;
    }
    size_t off = (size_t)idx * 16;
    if (!l->key_hashes._buffer || off + 16 > l->key_hashes._length) {
        uint8_t zeros[16] = {0};
        return PyBytes_FromStringAndSize((const char *)zeros, 16);
    }
    return PyBytes_FromStringAndSize((const char *)(l->key_hashes._buffer + off), 16);
}

static int set_attr_steal(PyObject *obj, const char *name, PyObject *val) {
    if (!val) return -1;
    int rc = PyObject_SetAttrString(obj, name, val);
    Py_DECREF(val);
    return rc;
}

static PyObject *reader_loan_info(PyObject *self_obj, PyObject *args) {
    PyReaderLoan *l = (PyReaderLoan *)self_obj;
    Py_ssize_t idx = 0;
    if (!PyArg_ParseTuple(args, "n", &idx)) return NULL;
    if (l->state != LOAN_ACTIVE || idx < 0 || (uint64_t)idx >= (uint64_t)l->infos._length) {
        PyErr_SetString(PyExc_IndexError, "ReaderLoan info index out of range");
        return NULL;
    }
    const DDS_SampleInfo *si = &l->infos._buffer[idx];
    PyObject *py_si = zidl_py_rt_new_struct("DDS::SampleInfo");
    if (!py_si) return NULL;
    PyObject *py_ts = zidl_py_rt_new_struct("DDS::Time_t");
    if (!py_ts) { Py_DECREF(py_si); return NULL; }
    if (set_attr_steal(py_ts, "sec", PyLong_FromLong(si->source_timestamp.sec)) < 0 ||
        set_attr_steal(py_ts, "nanosec", PyLong_FromUnsignedLong(si->source_timestamp.nanosec)) < 0 ||
        set_attr_steal(py_si, "source_timestamp", py_ts) < 0) {
        Py_DECREF(py_si);
        return NULL;
    }
    if (set_attr_steal(py_si, "sample_state", PyLong_FromUnsignedLong(si->sample_state)) < 0 ||
        set_attr_steal(py_si, "view_state", PyLong_FromUnsignedLong(si->view_state)) < 0 ||
        set_attr_steal(py_si, "instance_state", PyLong_FromUnsignedLong(si->instance_state)) < 0 ||
        set_attr_steal(py_si, "instance_handle", PyLong_FromUnsignedLongLong(si->instance_handle)) < 0 ||
        set_attr_steal(py_si, "publication_handle", PyLong_FromUnsignedLongLong(si->publication_handle)) < 0 ||
        set_attr_steal(py_si, "disposed_generation_count", PyLong_FromLong(si->disposed_generation_count)) < 0 ||
        set_attr_steal(py_si, "no_writers_generation_count", PyLong_FromLong(si->no_writers_generation_count)) < 0 ||
        set_attr_steal(py_si, "sample_rank", PyLong_FromLong(si->sample_rank)) < 0 ||
        set_attr_steal(py_si, "generation_rank", PyLong_FromLong(si->generation_rank)) < 0 ||
        set_attr_steal(py_si, "absolute_generation_rank", PyLong_FromLong(si->absolute_generation_rank)) < 0 ||
        set_attr_steal(py_si, "valid_data", PyBool_FromLong(si->valid_data ? 1 : 0)) < 0) {
        Py_DECREF(py_si);
        return NULL;
    }
    return py_si;
}

static PyObject *reader_loan_return(PyObject *self_obj, PyObject *args) {
    (void)args;
    PyReaderLoan *l = (PyReaderLoan *)self_obj;
    if (l->state == LOAN_INACTIVE || l->state == LOAN_DEFERRED_RETURN) return PyLong_FromLong(DDS_RETCODE_OK);
    if (l->state == LOAN_BUSY) return PyLong_FromLong(DDS_RETCODE_PRECONDITION_NOT_MET);
    if (l->export_count > 0) {
        /* Defer native return until all exported zero-copy views/slices drop. */
        l->state = LOAN_DEFERRED_RETURN;
        return PyLong_FromLong(DDS_RETCODE_OK);
    }
    int retired = 0;
    DDS_DataReader r = (DDS_DataReader)zidl_py_rt_handle_ptr(l->reader_obj, &retired);
    if (retired || !r) { l->state = LOAN_INACTIVE; return PyLong_FromLong(DDS_RETCODE_ALREADY_DELETED); }
    l->state = LOAN_BUSY;
    DDS_ReturnCode_t rc;
    Py_BEGIN_ALLOW_THREADS
    rc = DDS_DataReader_return_loan_raw(r, &l->payloads, &l->key_hashes, &l->infos);
    Py_END_ALLOW_THREADS
    l->state = (rc == DDS_RETCODE_OK) ? LOAN_INACTIVE : LOAN_ACTIVE;
    return PyLong_FromLong(rc);
}

static PyObject *reader_loan_return_failed(PyObject *self_obj, PyObject *args) {
    PyReaderLoan *l = (PyReaderLoan *)self_obj;
    PyObject *py_failed = NULL;
    if (!PyArg_ParseTuple(args, "O", &py_failed)) return NULL;
    const uint8_t *fp = NULL;
    uint32_t flen = 0;
    PyObject *failed_pin = NULL;
    if (parse_bytes_for_nogil(py_failed, &fp, &flen, &failed_pin, "failed") < 0) return NULL;
    if (l->export_count > 0) {
        Py_XDECREF(failed_pin);
        PyErr_SetString(PyExc_BufferError, "cannot return_loan_failed while exported views are active");
        return NULL;
    }
    if (l->state == LOAN_INACTIVE || l->state == LOAN_DEFERRED_RETURN) {
        Py_XDECREF(failed_pin);
        return PyLong_FromLong(DDS_RETCODE_OK);
    }
    if (l->state == LOAN_BUSY) {
        Py_XDECREF(failed_pin);
        return PyLong_FromLong(DDS_RETCODE_PRECONDITION_NOT_MET);
    }
    int retired = 0;
    DDS_DataReader r = (DDS_DataReader)zidl_py_rt_handle_ptr(l->reader_obj, &retired);
    if (retired || !r) { Py_XDECREF(failed_pin); l->state = LOAN_INACTIVE; return PyLong_FromLong(DDS_RETCODE_ALREADY_DELETED); }
    DDS_OctetSeq fseq = { ._maximum = flen, ._length = flen, ._buffer = (uint8_t *)fp, ._release = false };
    l->state = LOAN_BUSY;
    DDS_ReturnCode_t rc;
    Py_BEGIN_ALLOW_THREADS
    rc = DDS_DataReader_return_loan_raw_failed(r, &l->payloads, &l->key_hashes, &l->infos, &fseq);
    Py_END_ALLOW_THREADS
    Py_XDECREF(failed_pin);
    l->state = (rc == DDS_RETCODE_OK) ? LOAN_INACTIVE : LOAN_ACTIVE;
    return PyLong_FromLong(rc);
}

static PyObject *reader_loan_enter(PyObject *self_obj, PyObject *args) {
    (void)args;
    Py_INCREF(self_obj);
    return self_obj;
}

static PyObject *reader_loan_exit(PyObject *self_obj, PyObject *args) {
    (void)args;
    PyObject *r = reader_loan_return(self_obj, NULL);
    Py_XDECREF(r);
    Py_RETURN_NONE;
}

static PyGetSetDef g_reader_loan_getset[] = {
    {"count", reader_loan_get_count, NULL, NULL, NULL},
    {NULL, NULL, NULL, NULL, NULL}
};

static PyMethodDef g_reader_loan_methods[] = {
    {"payload", reader_loan_payload, METH_VARARGS, NULL},
    {"payload_view", reader_loan_payload_view, METH_VARARGS, NULL},
    {"key_hash", reader_loan_key_hash, METH_VARARGS, NULL},
    {"info", reader_loan_info, METH_VARARGS, NULL},
    {"return_loan", reader_loan_return, METH_NOARGS, NULL},
    {"return_loan_failed", reader_loan_return_failed, METH_VARARGS, NULL},
    {"__enter__", reader_loan_enter, METH_NOARGS, NULL},
    {"__exit__", reader_loan_exit, METH_VARARGS, NULL},
    {NULL, NULL, 0, NULL}
};

static PyType_Slot g_reader_loan_slots[] = {
    {Py_tp_dealloc, (void *)reader_loan_dealloc},
    {Py_tp_methods, g_reader_loan_methods},
    {Py_tp_getset, g_reader_loan_getset},
    {0, NULL}
};

static PyType_Spec g_reader_loan_spec = {
    "zzdds._zzdds_py.ReaderLoan",
    sizeof(PyReaderLoan),
    0,
    Py_TPFLAGS_DEFAULT,
    g_reader_loan_slots
};

static PyObject *rt_take_raw_loan(PyObject *mod, PyObject *args) {
    (void)mod;
    PyObject *py_reader = NULL;
    unsigned long long handle = 0;
    PyObject *py_cond = Py_None;
    unsigned int sample_states = 0xFFFFu;
    unsigned int view_states = 0xFFFFu;
    unsigned int instance_states = 0xFFFFu;
    int max_samples = 1;
    int next_instance = 0;
    int read_only = 0;
    if (!PyArg_ParseTuple(args, "OKOIIIipp",
                          &py_reader, &handle, &py_cond,
                          &sample_states, &view_states, &instance_states,
                          &max_samples, &next_instance, &read_only)) return NULL;
    int retired = 0;
    DDS_DataReader r = (DDS_DataReader)require_handle(py_reader, "reader", &retired);
    if (retired) return Py_BuildValue("(iO)", (int)DDS_RETCODE_ALREADY_DELETED, Py_None);
    if (!r) return NULL;

    DDS_ReadCondition cond = NULL;
    if (py_cond && py_cond != Py_None) {
        int c_ret = 0;
        cond = (DDS_ReadCondition)require_handle(py_cond, "condition", &c_ret);
        if (c_ret) return Py_BuildValue("(iO)", (int)DDS_RETCODE_ALREADY_DELETED, Py_None);
        if (!cond) return NULL;
    }

    DDS_OctetSeqSeq payloads;
    DDS_OctetSeq key_hashes;
    DDS_SampleInfoSeq infos;
    memset(&payloads, 0, sizeof(payloads));
    memset(&key_hashes, 0, sizeof(key_hashes));
    memset(&infos, 0, sizeof(infos));

    DDS_ReturnCode_t rc;
    Py_BEGIN_ALLOW_THREADS
    if (next_instance) {
        rc = read_only
            ? DDS_DataReader_read_next_instance_raw(r, &payloads, &key_hashes, &infos, (DDS_InstanceHandle_t)handle, cond, sample_states, view_states, instance_states, (int32_t)max_samples)
            : DDS_DataReader_take_next_instance_raw(r, &payloads, &key_hashes, &infos, (DDS_InstanceHandle_t)handle, cond, sample_states, view_states, instance_states, (int32_t)max_samples);
    } else {
        rc = read_only
            ? DDS_DataReader_read_raw(r, &payloads, &key_hashes, &infos, (DDS_InstanceHandle_t)handle, cond, sample_states, view_states, instance_states, (int32_t)max_samples)
            : DDS_DataReader_take_raw(r, &payloads, &key_hashes, &infos, (DDS_InstanceHandle_t)handle, cond, sample_states, view_states, instance_states, (int32_t)max_samples);
    }
    Py_END_ALLOW_THREADS

    if (rc != DDS_RETCODE_OK) {
        return Py_BuildValue("(iO)", (int)rc, Py_None);
    }
    PyReaderLoan *loan = PyObject_New(PyReaderLoan, (PyTypeObject *)g_reader_loan_type);
    if (!loan) {
        Py_BEGIN_ALLOW_THREADS
        (void)DDS_DataReader_return_loan_raw(r, &payloads, &key_hashes, &infos);
        Py_END_ALLOW_THREADS
        return NULL;
    }
    Py_INCREF(py_reader);
    loan->reader_obj = py_reader;
    loan->reader_ptr = r;
    loan->payloads = payloads;
    loan->key_hashes = key_hashes;
    loan->infos = infos;
    loan->state = LOAN_ACTIVE;
    loan->export_count = 0;
    PyObject *rc_obj = PyLong_FromLong(rc);
    if (!rc_obj) { Py_DECREF(loan); return NULL; }
    PyObject *tup = PyTuple_New(2);
    if (!tup) { Py_DECREF(rc_obj); Py_DECREF(loan); return NULL; }
    PyTuple_SetItem(tup, 0, rc_obj);
    PyTuple_SetItem(tup, 1, (PyObject *)loan);
    return tup;
}

static PyObject *rt_get_key_value_reader(PyObject *mod, PyObject *args) {
    (void)mod;
    PyObject *py_reader = NULL;
    unsigned long long handle = 0;
    if (!PyArg_ParseTuple(args, "OK", &py_reader, &handle)) return NULL;
    int retired = 0;
    DDS_DataReader r = (DDS_DataReader)require_handle(py_reader, "reader", &retired);
    if (retired) return Py_BuildValue("(iy#O)", (int)DDS_RETCODE_ALREADY_DELETED, "", (Py_ssize_t)0, Py_False);
    if (!r) return NULL;
    return rt_get_key_value_common(r, 0, (DDS_InstanceHandle_t)handle);
}

static PyObject *rt_lookup_instance_reader_raw(PyObject *mod, PyObject *args) {
    (void)mod;
    PyObject *py_reader = NULL;
    PyObject *py_kh = NULL;
    if (!PyArg_ParseTuple(args, "OO", &py_reader, &py_kh)) return NULL;
    int retired = 0;
    DDS_DataReader r = (DDS_DataReader)require_handle(py_reader, "reader", &retired);
    if (retired) return PyLong_FromUnsignedLongLong(0);
    if (!r) return NULL;
    uint8_t kh[16];
    if (copy_key_hash16(py_kh, kh) < 0) return NULL;
    DDS_InstanceHandle_t h;
    Py_BEGIN_ALLOW_THREADS
    h = zzdds_lookup_instance_reader(r, kh);
    Py_END_ALLOW_THREADS
    return PyLong_FromUnsignedLongLong((unsigned long long)h);
}

/* ── CFT fallback matching ───────────────────────────────────────────────── */

typedef struct py_cft_match_ctx {
    PyObject *accessor;
    PyObject *keep_list;
} py_cft_match_ctx;

static bool py_cft_field_get(void *raw, const char *field, size_t field_len, zzdds_filter_value *out) {
    py_cft_match_ctx *ctx = (py_cft_match_ctx *)raw;
    if (!ctx || !ctx->accessor) return false;
    PyObject *fname = PyUnicode_FromStringAndSize(field ? field : "", (Py_ssize_t)field_len);
    if (!fname) { PyErr_Clear(); return false; }
    PyObject *res = PyObject_CallFunctionObjArgs(ctx->accessor, fname, NULL);
    Py_DECREF(fname);
    if (!res) { PyErr_Clear(); return false; }
    if (PyUnicode_Check(res)) {
        if (!ctx->keep_list) {
            ctx->keep_list = PyList_New(0);
            if (!ctx->keep_list) { PyErr_Clear(); Py_DECREF(res); return false; }
        }
        if (PyList_Append(ctx->keep_list, res) < 0) {
            PyErr_Clear();
            Py_DECREF(res);
            return false;
        }
        bool ok = py_fill_filter_value(res, out, NULL, 0);
        Py_DECREF(res); /* keep_list retains the reference until match_sample returns */
        return ok;
    }
    bool ok = py_fill_filter_value(res, out, NULL, 0);
    Py_DECREF(res);
    return ok;
}

static PyObject *rt_cft_match_sample(PyObject *mod, PyObject *args) {
    (void)mod;
    PyObject *py_cft = NULL;
    PyObject *accessor = NULL;
    if (!PyArg_ParseTuple(args, "OO", &py_cft, &accessor)) return NULL;
    if (!py_cft || py_cft == Py_None) Py_RETURN_TRUE;
    DDS_ContentFilteredTopic cft = (DDS_ContentFilteredTopic)zidl_py_rt_handle_ptr(py_cft, NULL);
    if (!cft) Py_RETURN_TRUE;
    py_cft_match_ctx ctx = { .accessor = accessor, .keep_list = NULL };
    bool matched = zzdds_cft_match_sample(cft, &ctx, py_cft_field_get);
    Py_XDECREF(ctx.keep_list);
    return PyBool_FromLong(matched ? 1 : 0);
}

/* Which of a registered type's getters answers a filter first
 * (zzdds_set_type_field_access). */
static PyObject *rt_set_type_field_access(PyObject *mod, PyObject *args) {
    (void)mod;
    PyObject *py_dp = NULL;
    const char *type_name = NULL;
    int access = 0;
    if (!PyArg_ParseTuple(args, "Osi", &py_dp, &type_name, &access)) return NULL;
    int retired = 0;
    DDS_DomainParticipant dp = (DDS_DomainParticipant)require_handle(py_dp, "participant", &retired);
    if (retired) return PyLong_FromLong(DDS_RETCODE_ALREADY_DELETED);
    if (!dp) return NULL;
    return PyLong_FromLong(zzdds_set_type_field_access(dp, type_name, access));
}

/* A ContentFilteredTopic's filter over serialized samples (zzdds_cdr_filter),
 * owned by a capsule, or None. Its state changes under the GIL: closing
 * refuses new matches, and the last match running deletes the filter, so a
 * close on another thread, or through a copy sharing the capsule, never frees
 * a filter in use. A capsule collected unclosed deletes it. */
static const char *const CDR_FILTER_CAPSULE = "zzdds.cdr_filter";

typedef struct {
    zzdds_cdr_filter *filter; /* NULL once deleted */
    Py_ssize_t active;        /* matches running without the GIL */
    int closed;
} py_cdr_filter;

/* With the GIL held. */
static void py_cdr_filter_release_if_idle(py_cdr_filter *owner) {
    if (owner->closed && owner->active == 0 && owner->filter) {
        zzdds_cdr_filter *f = owner->filter;
        owner->filter = NULL;
        zzdds_cdr_filter_delete(f);
    }
}

static void py_cdr_filter_capsule_destructor(PyObject *cap) {
    py_cdr_filter *owner = (py_cdr_filter *)PyCapsule_GetPointer(cap, CDR_FILTER_CAPSULE);
    if (!owner) { PyErr_Clear(); return; }
    /* A running match holds a reference to the capsule, so none is active. */
    owner->closed = 1;
    py_cdr_filter_release_if_idle(owner);
    free(owner);
}

static PyObject *rt_cdr_filter_create(PyObject *mod, PyObject *args) {
    (void)mod;
    PyObject *py_cft = NULL;
    if (!PyArg_ParseTuple(args, "O", &py_cft)) return NULL;
    DDS_ContentFilteredTopic cft = (DDS_ContentFilteredTopic)zidl_py_rt_handle_ptr(py_cft, NULL);
    zzdds_cdr_filter *f = cft ? zzdds_cdr_filter_create(cft) : NULL;
    if (!f) Py_RETURN_NONE;
    py_cdr_filter *owner = (py_cdr_filter *)calloc(1, sizeof(py_cdr_filter));
    if (!owner) { zzdds_cdr_filter_delete(f); return PyErr_NoMemory(); }
    owner->filter = f;
    PyObject *cap = PyCapsule_New(owner, CDR_FILTER_CAPSULE, py_cdr_filter_capsule_destructor);
    if (!cap) { zzdds_cdr_filter_delete(f); free(owner); }
    return cap;
}

/* Whether the filter's reader would deliver the serialized sample. Without
 * the GIL, as at a reader: a generated getter takes it for each call. */
static PyObject *rt_cdr_filter_match(PyObject *mod, PyObject *args) {
    (void)mod;
    PyObject *cap = NULL;
    Py_buffer payload;
    if (!PyArg_ParseTuple(args, "Oy*", &cap, &payload)) return NULL;
    py_cdr_filter *owner = (py_cdr_filter *)PyCapsule_GetPointer(cap, CDR_FILTER_CAPSULE);
    if (!owner) { PyBuffer_Release(&payload); return NULL; }
    if (owner->closed) {
        PyBuffer_Release(&payload);
        PyErr_SetString(PyExc_ValueError, "CdrFilter is closed");
        return NULL;
    }
    zzdds_cdr_filter *f = owner->filter;
    owner->active++;
    bool matched;
    Py_BEGIN_ALLOW_THREADS
    matched = zzdds_cdr_filter_match(f, (const uint8_t *)payload.buf, (size_t)payload.len);
    Py_END_ALLOW_THREADS
    owner->active--;
    py_cdr_filter_release_if_idle(owner);
    PyBuffer_Release(&payload);
    return PyBool_FromLong(matched ? 1 : 0);
}

/* Closes the filter: no new matches, and the filter is deleted once the
 * matches running finish. Closing again does nothing. */
static PyObject *rt_cdr_filter_delete(PyObject *mod, PyObject *args) {
    (void)mod;
    PyObject *cap = NULL;
    if (!PyArg_ParseTuple(args, "O", &cap)) return NULL;
    py_cdr_filter *owner = (py_cdr_filter *)PyCapsule_GetPointer(cap, CDR_FILTER_CAPSULE);
    if (!owner) return NULL;
    owner->closed = 1;
    py_cdr_filter_release_if_idle(owner);
    Py_RETURN_NONE;
}

/* ── WaitSet leased condition attachment ─────────────────────────────────── */

static void py_waitset_release_cond(void *release_ctx) {
    if (!release_ctx) return;
    if (zidl_py_rt_can_enter()) {
        PyGILState_STATE gs = PyGILState_Ensure();
        Py_DECREF((PyObject *)release_ctx);
        PyGILState_Release(gs);
    }
}

static PyObject *rt_waitset_attach_condition(PyObject *mod, PyObject *args) {
    (void)mod;
    PyObject *py_ws = NULL;
    PyObject *py_cond = NULL;
    if (!PyArg_ParseTuple(args, "OO", &py_ws, &py_cond)) return NULL;
    int ws_ret = 0;
    DDS_WaitSet ws = (DDS_WaitSet)require_handle(py_ws, "waitset", &ws_ret);
    if (ws_ret) return PyLong_FromLong(DDS_RETCODE_ALREADY_DELETED);
    if (!ws) return NULL;
    if (!py_cond || py_cond == Py_None) {
        DDS_ReturnCode_t rc;
        Py_BEGIN_ALLOW_THREADS
        rc = zzdds_waitset_attach_condition_with_release(ws, NULL, NULL, NULL, NULL);
        Py_END_ALLOW_THREADS
        return PyLong_FromLong(rc);
    }
    int c_ret = 0;
    DDS_Condition cond = (DDS_Condition)zidl_py_rt_handle_ptr(py_cond, &c_ret);
    if (c_ret || !cond) return PyLong_FromLong(DDS_RETCODE_BAD_PARAMETER);

    Py_INCREF(py_cond);
    bool accepted = false;
    DDS_ReturnCode_t rc;
    Py_BEGIN_ALLOW_THREADS
    rc = zzdds_waitset_attach_condition_with_release(ws, cond, (void *)py_cond, py_waitset_release_cond, &accepted);
    Py_END_ALLOW_THREADS
    if (rc != DDS_RETCODE_OK || !accepted) {
        Py_DECREF(py_cond);
    }
    return PyLong_FromLong(rc);
}

static PyObject *waitset_result_to_list(zzdds_waitset_result *res) {
    uint32_t n = res ? zzdds_waitset_result_length(res) : 0;
    PyObject *list = PyList_New((Py_ssize_t)n);
    if (!list) return NULL;
    for (uint32_t i = 0; i < n; i++) {
        void *rctx = zzdds_waitset_result_release_ctx(res, i);
        PyObject *item = NULL;
        if (rctx) {
            item = (PyObject *)rctx;
            Py_INCREF(item);
        } else {
            DDS_Condition c = zzdds_waitset_result_condition(res, i);
            item = zidl_py_rt_box_in_callback((void *)c, "DDS::Condition");
        }
        if (!item) { Py_DECREF(list); return NULL; }
        PyList_SetItem(list, (Py_ssize_t)i, item);
    }
    return list;
}

static PyObject *rt_waitset_wait(PyObject *mod, PyObject *args) {
    (void)mod;
    PyObject *py_ws = NULL;
    int sec = 0;
    unsigned int nanosec = 0;
    if (!PyArg_ParseTuple(args, "OiI", &py_ws, &sec, &nanosec)) return NULL;
    int ws_ret = 0;
    DDS_WaitSet ws = (DDS_WaitSet)require_handle(py_ws, "waitset", &ws_ret);
    if (ws_ret) return Py_BuildValue("(i[])", (int)DDS_RETCODE_ALREADY_DELETED);
    if (!ws) return NULL;

    DDS_Duration_t dur = { .sec = (int32_t)sec, .nanosec = (uint32_t)nanosec };
    zzdds_waitset_result *res = NULL;
    DDS_ReturnCode_t rc;
    Py_BEGIN_ALLOW_THREADS
    rc = zzdds_waitset_wait_leased(ws, &dur, &res);
    Py_END_ALLOW_THREADS
    if (rc != DDS_RETCODE_OK) {
        if (res) {
            Py_BEGIN_ALLOW_THREADS
            zzdds_waitset_result_free(res);
            Py_END_ALLOW_THREADS
        }
        return Py_BuildValue("(i[])", (int)rc);
    }
    PyObject *list = waitset_result_to_list(res);
    Py_BEGIN_ALLOW_THREADS
    zzdds_waitset_result_free(res);
    Py_END_ALLOW_THREADS
    if (!list) return NULL;
    PyObject *rc_obj = PyLong_FromLong(rc);
    if (!rc_obj) { Py_DECREF(list); return NULL; }
    PyObject *tup = PyTuple_New(2);
    if (!tup) { Py_DECREF(rc_obj); Py_DECREF(list); return NULL; }
    PyTuple_SetItem(tup, 0, rc_obj);
    PyTuple_SetItem(tup, 1, list);
    return tup;
}

static PyObject *rt_waitset_get_conditions(PyObject *mod, PyObject *args) {
    (void)mod;
    PyObject *py_ws = NULL;
    if (!PyArg_ParseTuple(args, "O", &py_ws)) return NULL;
    int ws_ret = 0;
    DDS_WaitSet ws = (DDS_WaitSet)require_handle(py_ws, "waitset", &ws_ret);
    if (ws_ret) return Py_BuildValue("(i[])", (int)DDS_RETCODE_ALREADY_DELETED);
    if (!ws) return NULL;

    zzdds_waitset_result *res = NULL;
    DDS_ReturnCode_t rc;
    Py_BEGIN_ALLOW_THREADS
    rc = zzdds_waitset_get_conditions_leased(ws, &res);
    Py_END_ALLOW_THREADS
    if (rc != DDS_RETCODE_OK) {
        if (res) {
            Py_BEGIN_ALLOW_THREADS
            zzdds_waitset_result_free(res);
            Py_END_ALLOW_THREADS
        }
        return Py_BuildValue("(i[])", (int)rc);
    }
    PyObject *list = waitset_result_to_list(res);
    Py_BEGIN_ALLOW_THREADS
    zzdds_waitset_result_free(res);
    Py_END_ALLOW_THREADS
    if (!list) return NULL;
    PyObject *rc_obj = PyLong_FromLong(rc);
    if (!rc_obj) { Py_DECREF(list); return NULL; }
    PyObject *tup = PyTuple_New(2);
    if (!tup) { Py_DECREF(rc_obj); Py_DECREF(list); return NULL; }
    PyTuple_SetItem(tup, 0, rc_obj);
    PyTuple_SetItem(tup, 1, list);
    return tup;
}

/* ── Process config & zzdds extension-view narrowing ─────────────────────── */

static PyObject *rt_configure_from_file(PyObject *mod, PyObject *args) {
    (void)mod;
    const char *path = NULL;
    if (!PyArg_ParseTuple(args, "s", &path)) return NULL;
    DDS_ReturnCode_t rc;
    Py_BEGIN_ALLOW_THREADS
    rc = zzdds_process_configure_from_file(path, NULL);
    Py_END_ALLOW_THREADS
    return PyLong_FromLong(rc);
}

#define DEFINE_NARROW_FN(fn_name, dds_ty, ext_ty, conv_fn, ext_tag)                 \
static PyObject *fn_name(PyObject *mod, PyObject *args) {                           \
    (void)mod;                                                                      \
    PyObject *obj = NULL;                                                           \
    if (!PyArg_ParseTuple(args, "O", &obj)) return NULL;                            \
    int retired = 0;                                                                \
    dds_ty h = (dds_ty)require_handle(obj, #dds_ty, &retired);                      \
    if (retired) Py_RETURN_NONE;                                                    \
    if (!h) return NULL;                                                            \
    ext_ty ext = conv_fn(h);                                                        \
    return box_entity_pair((void *)ext, ext_tag);                                   \
}

DEFINE_NARROW_FN(rt_as_zzdds_factory, DDS_DomainParticipantFactory, zzdds_DomainParticipantFactory,
                 DDS_DomainParticipantFactory_as_zzdds_DomainParticipantFactory, "zzdds::DomainParticipantFactory")
DEFINE_NARROW_FN(rt_as_zzdds_participant, DDS_DomainParticipant, zzdds_DomainParticipant,
                 DDS_DomainParticipant_as_zzdds_DomainParticipant, "zzdds::DomainParticipant")
DEFINE_NARROW_FN(rt_as_zzdds_topic, DDS_Topic, zzdds_Topic,
                 DDS_Topic_as_zzdds_Topic, "zzdds::Topic")
DEFINE_NARROW_FN(rt_as_zzdds_publisher, DDS_Publisher, zzdds_Publisher,
                 DDS_Publisher_as_zzdds_Publisher, "zzdds::Publisher")
DEFINE_NARROW_FN(rt_as_zzdds_subscriber, DDS_Subscriber, zzdds_Subscriber,
                 DDS_Subscriber_as_zzdds_Subscriber, "zzdds::Subscriber")
DEFINE_NARROW_FN(rt_as_zzdds_data_writer, DDS_DataWriter, zzdds_DataWriter,
                 DDS_DataWriter_as_zzdds_DataWriter, "zzdds::DataWriter")
DEFINE_NARROW_FN(rt_as_zzdds_data_reader, DDS_DataReader, zzdds_DataReader,
                 DDS_DataReader_as_zzdds_DataReader, "zzdds::DataReader")
DEFINE_NARROW_FN(rt_as_zzdds_cft, DDS_ContentFilteredTopic, zzdds_ContentFilteredTopic,
                 DDS_ContentFilteredTopic_as_zzdds_ContentFilteredTopic, "zzdds::ContentFilteredTopic")

static PyMethodDef g_rt_methods[] = {
    {"_rt_register_type_support", rt_register_type_support, METH_VARARGS, NULL},
    {"_rt_register_type_metadata", rt_register_type_metadata, METH_VARARGS, NULL},
    {"_rt_loan_raw", rt_loan_raw, METH_VARARGS, NULL},
    {"_rt_write_via_loan", rt_write_via_loan, METH_VARARGS, NULL},
    {"_rt_write_raw", rt_write_raw, METH_VARARGS, NULL},
    {"_rt_register_instance_raw", rt_register_instance_raw, METH_VARARGS, NULL},
    {"_rt_get_key_value_writer", rt_get_key_value_writer, METH_VARARGS, NULL},
    {"_rt_lookup_instance_writer_raw", rt_lookup_instance_writer_raw, METH_VARARGS, NULL},
    {"_rt_take_raw_loan", rt_take_raw_loan, METH_VARARGS, NULL},
    {"_rt_get_key_value_reader", rt_get_key_value_reader, METH_VARARGS, NULL},
    {"_rt_lookup_instance_reader_raw", rt_lookup_instance_reader_raw, METH_VARARGS, NULL},
    {"_rt_cft_match_sample", rt_cft_match_sample, METH_VARARGS, NULL},
    {"_rt_set_type_field_access", rt_set_type_field_access, METH_VARARGS, NULL},
    {"_rt_cdr_filter_create", rt_cdr_filter_create, METH_VARARGS, NULL},
    {"_rt_cdr_filter_match", rt_cdr_filter_match, METH_VARARGS, NULL},
    {"_rt_cdr_filter_delete", rt_cdr_filter_delete, METH_VARARGS, NULL},
    {"_rt_waitset_attach_condition", rt_waitset_attach_condition, METH_VARARGS, NULL},
    {"_rt_waitset_wait", rt_waitset_wait, METH_VARARGS, NULL},
    {"_rt_waitset_get_conditions", rt_waitset_get_conditions, METH_VARARGS, NULL},
    {"_rt_configure_from_file", rt_configure_from_file, METH_VARARGS, NULL},
    {"_rt_as_zzdds_factory", rt_as_zzdds_factory, METH_VARARGS, NULL},
    {"_rt_as_zzdds_participant", rt_as_zzdds_participant, METH_VARARGS, NULL},
    {"_rt_as_zzdds_topic", rt_as_zzdds_topic, METH_VARARGS, NULL},
    {"_rt_as_zzdds_publisher", rt_as_zzdds_publisher, METH_VARARGS, NULL},
    {"_rt_as_zzdds_subscriber", rt_as_zzdds_subscriber, METH_VARARGS, NULL},
    {"_rt_as_zzdds_data_writer", rt_as_zzdds_data_writer, METH_VARARGS, NULL},
    {"_rt_as_zzdds_data_reader", rt_as_zzdds_data_reader, METH_VARARGS, NULL},
    {"_rt_as_zzdds_cft", rt_as_zzdds_cft, METH_VARARGS, NULL},
    {NULL, NULL, 0, NULL}
};

int zzdds_python_runtime_init(PyObject *module) {
    if (!g_writer_loan_type) {
        g_writer_loan_type = PyType_FromSpec(&g_writer_loan_spec);
        if (!g_writer_loan_type) return -1;
    }
    if (!g_reader_loan_type) {
        g_reader_loan_type = PyType_FromSpec(&g_reader_loan_spec);
        if (!g_reader_loan_type) return -1;
    }
    if (!g_reader_loan_view_type) {
        g_reader_loan_view_type = PyType_FromSpec(&g_reader_loan_view_spec);
        if (!g_reader_loan_view_type) return -1;
    }
    Py_INCREF(g_writer_loan_type);
    if (PyModule_AddObject(module, "WriterLoan", g_writer_loan_type) < 0) {
        Py_DECREF(g_writer_loan_type);
        return -1;
    }
    Py_INCREF(g_reader_loan_type);
    if (PyModule_AddObject(module, "ReaderLoan", g_reader_loan_type) < 0) {
        Py_DECREF(g_reader_loan_type);
        return -1;
    }
    if (zidl_py_register_zzdds(module) < 0) return -1;
    if (PyModule_AddFunctions(module, g_rt_methods) < 0) return -1;
    return 0;
}
