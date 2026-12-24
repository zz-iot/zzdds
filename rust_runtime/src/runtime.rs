//! Hand-written Rust runtime bridge backing `zzdds` typed wrappers, zero-copy
//! loans, WaitSet leased attachments, CFT matching, extension narrowing, and
//! custom `ZidlAllocator` injection.

use ::core::ffi::{c_char, c_int, c_void};
use ::core::fmt;
use ::core::marker::PhantomData;
use ::std::ffi::CString;

use zidl_cdr::{ByteOrder, CdrError, CdrOutput, CdrReader, CdrWriter, Extensibility, FilterFieldValue, XcdrVersion};

use crate::dcps::{__zidl_ffi as dcps_ffi, DDS};
use crate::ext_gen::zzdds as ext;

/// Invalid source timestamp sentinel — instructs `zzdds` to stamp with the
/// current clock (equivalent to plain `write` / `dispose` / `unregister`).
pub const TIME_INVALID: DDS::Time_t = DDS::Time_t {
    sec: DDS::TIME_INVALID_SEC,
    nanosec: DDS::TIME_INVALID_NSEC,
};

// ── Low-level C-ABI declarations from include/zzdds_c.h ──────────────────────

#[repr(C)]
#[derive(Copy, Clone)]
struct ZzddsFilterValue {
    kind: c_int,
    i: i64,
    u: u64,
    f: f64,
    f128_bytes: [u8; 16],
    s_ptr: *const u8,
    s_len: usize,
}

impl ZzddsFilterValue {
    const ZERO: Self = Self {
        kind: 0,
        i: 0,
        u: 0,
        f: 0.0,
        f128_bytes: [0u8; 16],
        s_ptr: ::core::ptr::null(),
        s_len: 0,
    };
}

type ZzddsComputeKeyHashFn =
    unsafe extern "C" fn(payload: *const u8, len: usize, hash_out: *mut u8) -> c_int;
type ZzddsGetFieldFromCdrFn = unsafe extern "C" fn(
    payload: *const u8,
    payload_len: usize,
    field: *const c_char,
    field_len: usize,
    out: *mut ZzddsFilterValue,
    scratch: *mut u8,
    scratch_len: usize,
) -> bool;
#[repr(C)]
struct ZzddsFilterField {
    name: *const c_char,
    name_len: usize,
    scratch: *mut u8,
    scratch_len: usize,
    value: ZzddsFilterValue,
}

type ZzddsGetFieldsFromCdrFn = unsafe extern "C" fn(
    ctx: *mut c_void,
    payload: *const u8,
    payload_len: usize,
    fields: *mut ZzddsFilterField,
    count: usize,
) -> bool;

type ZzddsProcessSampleFn = unsafe extern "C" fn(
    payload: *const u8,
    payload_len: usize,
    key_only: c_int,
    hash_out: *mut u8,
) -> c_int;
type ZzddsProjectKeyFn = unsafe extern "C" fn(
    ctx: *mut c_void,
    sample: *const u8,
    sample_len: usize,
    out: *mut u8,
    out_size: usize,
    out_len: *mut usize,
) -> DDS::ReturnCode_t;
type ZzddsFieldGetFn = unsafe extern "C" fn(
    ctx: *mut c_void,
    field: *const c_char,
    field_len: usize,
    out: *mut ZzddsFilterValue,
) -> bool;
type ZzddsConditionReleaseFn = unsafe extern "C" fn(release_ctx: *mut c_void);

#[repr(C)]
struct ZzddsWaitSetResult {
    _opaque: [u8; 0],
}

/// Shared C allocator vtable (`zidl_allocator.h`) for stable-Rust custom
/// allocator injection into `zzdds` factories and process configuration.
///
/// The `ZidlAllocator` struct and its `ctx` must outlive every object created
/// through it.
#[repr(C)]
#[derive(Copy, Clone)]
pub struct ZidlAllocator {
    pub ctx: *mut c_void,
    pub alloc: Option<unsafe extern "C" fn(ctx: *mut c_void, len: usize, alignment: usize) -> *mut c_void>,
    pub resize: Option<
        unsafe extern "C" fn(
            ctx: *mut c_void,
            ptr: *mut c_void,
            old_len: usize,
            new_len: usize,
            alignment: usize,
        ) -> bool,
    >,
    pub free: Option<
        unsafe extern "C" fn(ctx: *mut c_void, ptr: *mut c_void, len: usize, alignment: usize),
    >,
}

extern "C" {
    fn zzdds_register_type_support_batch(
        participant: *mut c_void,
        type_name: *const c_char,
        compute_key_hash_fn: Option<ZzddsComputeKeyHashFn>,
        compute_key_hash_key_only_fn: Option<ZzddsComputeKeyHashFn>,
        get_field_fn: Option<ZzddsGetFieldFromCdrFn>,
        get_fields_fn: Option<ZzddsGetFieldsFromCdrFn>,
    ) -> c_int;

    fn zzdds_register_type_support_checked_batch(
        participant: *mut c_void,
        type_name: *const c_char,
        process_sample_fn: Option<ZzddsProcessSampleFn>,
        has_key: c_int,
        get_field_fn: Option<ZzddsGetFieldFromCdrFn>,
        get_fields_fn: Option<ZzddsGetFieldsFromCdrFn>,
    ) -> c_int;

    fn zzdds_register_type_metadata(
        participant: *mut c_void,
        type_name: *const c_char,
        type_information: *const u8,
        type_information_len: usize,
        type_objects: *const u8,
        type_objects_len: usize,
    ) -> DDS::ReturnCode_t;

    fn zzdds_set_key_projection(
        participant: *mut c_void,
        type_name: *const c_char,
        func: Option<ZzddsProjectKeyFn>,
        ctx: *mut c_void,
        ctx_deinit: Option<unsafe extern "C" fn(*mut c_void)>,
    ) -> DDS::ReturnCode_t;

    fn zzdds_register_instance_raw(
        writer: *mut c_void,
        key_hash: *const u8,
        key_cdr: *const u8,
        key_cdr_len: usize,
    ) -> DDS::InstanceHandle_t;

    fn zzdds_get_key_value_writer(
        writer: *mut c_void,
        handle: DDS::InstanceHandle_t,
        buf: *mut u8,
        buf_size: usize,
        len_out: *mut usize,
        key_only_out: *mut c_int,
    ) -> DDS::ReturnCode_t;

    fn zzdds_lookup_instance_writer(
        writer: *mut c_void,
        key_hash: *const u8,
    ) -> DDS::InstanceHandle_t;

    fn zzdds_get_key_value_reader(
        reader: *mut c_void,
        handle: DDS::InstanceHandle_t,
        buf: *mut u8,
        buf_size: usize,
        len_out: *mut usize,
        key_only_out: *mut c_int,
    ) -> DDS::ReturnCode_t;

    fn zzdds_lookup_instance_reader(
        reader: *mut c_void,
        key_hash: *const u8,
    ) -> DDS::InstanceHandle_t;

    fn zzdds_cft_match_sample(
        cft: *mut c_void,
        ctx: *mut c_void,
        get: ZzddsFieldGetFn,
    ) -> bool;

    fn zzdds_waitset_attach_condition_with_release(
        waitset: *mut c_void,
        condition: *mut c_void,
        release_ctx: *mut c_void,
        release_fn: Option<ZzddsConditionReleaseFn>,
        out_accepted: *mut bool,
    ) -> DDS::ReturnCode_t;

    fn zzdds_waitset_wait_leased(
        waitset: *mut c_void,
        timeout: *const dcps_ffi::C_DDS_Duration_t,
        out: *mut *mut ZzddsWaitSetResult,
    ) -> DDS::ReturnCode_t;

    fn zzdds_waitset_get_conditions_leased(
        waitset: *mut c_void,
        out: *mut *mut ZzddsWaitSetResult,
    ) -> DDS::ReturnCode_t;

    fn zzdds_waitset_result_length(result: *const ZzddsWaitSetResult) -> u32;
    fn zzdds_waitset_result_release_ctx(
        result: *const ZzddsWaitSetResult,
        index: u32,
    ) -> *mut c_void;
    fn zzdds_waitset_result_condition(
        result: *const ZzddsWaitSetResult,
        index: u32,
    ) -> *mut c_void;
    fn zzdds_waitset_result_free(result: *mut ZzddsWaitSetResult);

    fn zzdds_process_configure_from_file(
        path: *const c_char,
        allocator: *const ZidlAllocator,
    ) -> DDS::ReturnCode_t;

    fn zzdds_DomainParticipantFactory_create_with_allocator(
        allocator: *const ZidlAllocator,
    ) -> *mut c_void;

    fn DDS_DomainParticipantFactory_as_zzdds_DomainParticipantFactory(
        factory: *mut c_void,
    ) -> *mut c_void;
    fn DDS_DomainParticipant_as_zzdds_DomainParticipant(
        participant: *mut c_void,
    ) -> *mut c_void;
    fn DDS_Topic_as_zzdds_Topic(topic: *mut c_void) -> *mut c_void;
    fn DDS_Publisher_as_zzdds_Publisher(publisher: *mut c_void) -> *mut c_void;
    fn DDS_Subscriber_as_zzdds_Subscriber(subscriber: *mut c_void) -> *mut c_void;
    fn DDS_DataWriter_as_zzdds_DataWriter(writer: *mut c_void) -> *mut c_void;
    fn DDS_DataReader_as_zzdds_DataReader(reader: *mut c_void) -> *mut c_void;
    fn DDS_ContentFilteredTopic_as_zzdds_ContentFilteredTopic(cft: *mut c_void) -> *mut c_void;
    fn zzdds_topic_as_description(topic: *mut c_void) -> *mut c_void;
}

// ── TopicType trait & typed errors / samples ─────────────────────────────────

/// One distinct field requested by the filter evaluator. An unavailable
/// field keeps its None value so short-circuited branches can ignore it.
pub struct FilterField<'a> {
    pub name: &'a str,
    pub value: Option<FilterFieldValue>,
}

/// A projection error discards all results and retries single-field lookups.
pub type FieldProjection = fn(&[u8], &mut [FilterField<'_>]) -> zidl_cdr::Result<()>;

/// Implemented automatically by `zidl -b rust --plugin zzdds` for
/// every non-nested IDL topic struct.
pub trait TopicType: Sized + Default + 'static {
    const TYPE_NAME: &'static str;
    const HAS_KEY: bool;
    const EXTENSIBILITY: Extensibility;
    /// Opt in to eager reads of distinct fields, including skipped branches.
    const GET_FIELDS_FROM_CDR: Option<FieldProjection> = None;

    fn serialize<O: CdrOutput>(&self, w: &mut CdrWriter<O>) -> zidl_cdr::Result<()>;
    fn deserialize(r: &mut CdrReader<'_>) -> zidl_cdr::Result<Self>;
    fn serialize_key<O: CdrOutput>(&self, w: &mut CdrWriter<O>) -> zidl_cdr::Result<()>;
    /// Decode the keys of a full sample. Only key fields of the result are used.
    fn deserialize_keys_from_sample(r: &mut CdrReader<'_>) -> zidl_cdr::Result<Self> {
        Self::deserialize(r)
    }
    fn deserialize_key(r: &mut CdrReader<'_>) -> zidl_cdr::Result<Self>;
    fn copy_key_fields_from(&mut self, other: &Self);
    fn compute_key_hash(&self) -> zidl_cdr::Result<[u8; 16]>;
    fn compute_key_hash_from_cdr(payload: &[u8]) -> zidl_cdr::Result<[u8; 16]>;
    fn compute_key_hash_from_cdr_key_only(payload: &[u8]) -> zidl_cdr::Result<[u8; 16]>;
    fn project_key_from_cdr(payload: &[u8]) -> zidl_cdr::Result<Vec<u8>>;
    fn process_sample_from_cdr(payload: &[u8], key_only: bool) -> zidl_cdr::Result<[u8; 16]>;
    fn get_field_from_cdr(
        payload: &[u8],
        field_name: &str,
    ) -> zidl_cdr::Result<Option<FilterFieldValue>>;
}

/// Error returned by typed read/take operations, preserving DDS `ReturnCode_t`
/// and CDR decode failures distinctly from `RETCODE_NO_DATA` (represented as
/// `Ok(None)` or `Ok(vec![])`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ReadError {
    /// Native DDS return code (e.g. `RETCODE_ALREADY_DELETED`, `RETCODE_NOT_ENABLED`, `RETCODE_ERROR`).
    Dds(DDS::ReturnCode_t),
    /// CDR deserialization failure after sample selection.
    Cdr(CdrError),
}

impl fmt::Display for ReadError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ReadError::Dds(rc) => write!(f, "DDS error (ReturnCode_t = {})", rc),
            ReadError::Cdr(err) => write!(f, "CDR decode error: {}", err),
        }
    }
}

impl std::error::Error for ReadError {}

impl From<CdrError> for ReadError {
    fn from(err: CdrError) -> Self {
        ReadError::Cdr(err)
    }
}

/// A per-sample CDR decode failure recorded while decoding a batch loan.
#[derive(Debug, Clone, PartialEq)]
pub struct SampleDecodeFailure {
    /// Zero-based index of the sample inside the returned batch loan.
    pub index: usize,
    /// `SampleInfo` metadata for the failed sample.
    pub info: DDS::SampleInfo,
    /// CDR deserialization error encountered for this sample.
    pub error: CdrError,
}

/// Error returned by batch `TypedDataReader` read/take operations.
#[derive(Debug, Clone, PartialEq)]
pub enum BatchReadError<T> {
    /// Native DDS return code (e.g. `RETCODE_ALREADY_DELETED`, `RETCODE_NOT_ENABLED`, `RETCODE_ERROR`).
    Dds(DDS::ReturnCode_t),
    /// One or more samples in the batch failed CDR deserialization. Any samples
    /// that decoded cleanly are preserved in `samples` alongside `failures` so
    /// callers never lose already-consumed valid samples or miss decode errors.
    PartialDecode {
        samples: Vec<Sample<T>>,
        failures: Vec<SampleDecodeFailure>,
    },
}

impl<T> fmt::Display for BatchReadError<T> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            BatchReadError::Dds(rc) => write!(f, "DDS error (ReturnCode_t = {})", rc),
            BatchReadError::PartialDecode { samples, failures } => {
                if let Some(first) = failures.first() {
                    write!(
                        f,
                        "CDR batch decode failed for {} sample(s) ({} decoded); first error at index {}: {}",
                        failures.len(),
                        samples.len(),
                        first.index,
                        first.error,
                    )
                } else {
                    write!(f, "CDR batch decode failed ({} decoded)", samples.len())
                }
            }
        }
    }
}

impl<T: fmt::Debug> std::error::Error for BatchReadError<T> {}

/// A decoded typed sample paired with its `DDS::SampleInfo` metadata.
#[derive(Debug, Clone, PartialEq)]
pub struct Sample<T> {
    pub data: T,
    pub info: DDS::SampleInfo,
    pub instance_handle: DDS::InstanceHandle_t,
    pub valid_data: bool,
    pub instance_state: DDS::InstanceStateKind,
}

// ── Monomorphized TypeSupport trampolines ────────────────────────────────────

unsafe extern "C" fn trampoline_key_hash<T: TopicType>(
    payload: *const u8,
    len: usize,
    hash_out: *mut u8,
) -> c_int {
    if hash_out.is_null() {
        return 1;
    }
    let res = ::std::panic::catch_unwind(::std::panic::AssertUnwindSafe(|| {
        let slice = if payload.is_null() || len == 0 {
            &[][..]
        } else {
            ::core::slice::from_raw_parts(payload, len)
        };
        T::compute_key_hash_from_cdr(slice)
    }));
    match res {
        Ok(Ok(hash)) => {
            ::core::ptr::copy_nonoverlapping(hash.as_ptr(), hash_out, 16);
            0
        }
        _ => 1,
    }
}

unsafe extern "C" fn trampoline_key_hash_key_only<T: TopicType>(
    payload: *const u8,
    len: usize,
    hash_out: *mut u8,
) -> c_int {
    if hash_out.is_null() {
        return 1;
    }
    let res = ::std::panic::catch_unwind(::std::panic::AssertUnwindSafe(|| {
        let slice = if payload.is_null() || len == 0 {
            &[][..]
        } else {
            ::core::slice::from_raw_parts(payload, len)
        };
        T::compute_key_hash_from_cdr_key_only(slice)
    }));
    match res {
        Ok(Ok(hash)) => {
            ::core::ptr::copy_nonoverlapping(hash.as_ptr(), hash_out, 16);
            0
        }
        _ => 1,
    }
}

unsafe extern "C" fn trampoline_process_sample<T: TopicType>(
    payload: *const u8,
    len: usize,
    key_only: c_int,
    hash_out: *mut u8,
) -> c_int {
    if hash_out.is_null() {
        return 1;
    }
    let res = ::std::panic::catch_unwind(::std::panic::AssertUnwindSafe(|| {
        let slice = if payload.is_null() || len == 0 {
            &[][..]
        } else {
            ::core::slice::from_raw_parts(payload, len)
        };
        T::process_sample_from_cdr(slice, key_only != 0)
    }));
    match res {
        Ok(Ok(hash)) => {
            ::core::ptr::copy_nonoverlapping(hash.as_ptr(), hash_out, 16);
            0
        }
        _ => 1,
    }
}

unsafe extern "C" fn trampoline_project_key<T: TopicType>(
    _ctx: *mut c_void,
    sample: *const u8,
    sample_len: usize,
    out: *mut u8,
    out_size: usize,
    out_len: *mut usize,
) -> DDS::ReturnCode_t {
    if out_len.is_null() {
        return DDS::RETCODE_BAD_PARAMETER;
    }
    let res = ::std::panic::catch_unwind(::std::panic::AssertUnwindSafe(|| {
        let slice = if sample.is_null() || sample_len == 0 {
            &[][..]
        } else {
            ::core::slice::from_raw_parts(sample, sample_len)
        };
        T::project_key_from_cdr(slice)
    }));
    match res {
        Ok(Ok(projected)) => {
            *out_len = projected.len();
            if projected.len() > out_size || (projected.len() > 0 && out.is_null()) {
                return DDS::RETCODE_PRECONDITION_NOT_MET;
            }
            if !projected.is_empty() {
                ::core::ptr::copy_nonoverlapping(projected.as_ptr(), out, projected.len());
            }
            DDS::RETCODE_OK
        }
        _ => DDS::RETCODE_ERROR,
    }
}

unsafe fn write_filter_value_into_scratch(
    fv: FilterFieldValue,
    out: *mut ZzddsFilterValue,
    scratch: *mut u8,
    scratch_len: usize,
) -> bool {
    match fv {
        FilterFieldValue::String(s) => {
            let bytes = s.as_bytes();
            if bytes.len() > scratch_len || (!bytes.is_empty() && scratch.is_null()) {
                return false;
            }
            if !bytes.is_empty() {
                ::core::ptr::copy_nonoverlapping(bytes.as_ptr(), scratch, bytes.len());
            }
            *out = ZzddsFilterValue {
                kind: 0,
                s_ptr: if bytes.is_empty() { ::core::ptr::null() } else { scratch },
                s_len: bytes.len(),
                ..ZzddsFilterValue::ZERO
            };
            true
        }
        FilterFieldValue::Bool(b) => {
            *out = ZzddsFilterValue {
                kind: 1,
                i: if b { 1 } else { 0 },
                ..ZzddsFilterValue::ZERO
            };
            true
        }
        FilterFieldValue::Int(i) => {
            *out = ZzddsFilterValue {
                kind: 1,
                i,
                ..ZzddsFilterValue::ZERO
            };
            true
        }
        FilterFieldValue::Uint(u) => {
            *out = ZzddsFilterValue {
                kind: 2,
                u,
                ..ZzddsFilterValue::ZERO
            };
            true
        }
        FilterFieldValue::Float32(f) => {
            *out = ZzddsFilterValue {
                kind: 3,
                f: f as f64,
                ..ZzddsFilterValue::ZERO
            };
            true
        }
        FilterFieldValue::Float(f) => {
            *out = ZzddsFilterValue {
                kind: 4,
                f,
                ..ZzddsFilterValue::ZERO
            };
            true
        }
        FilterFieldValue::Float128(v) => {
            *out = ZzddsFilterValue {
                kind: 5,
                f128_bytes: v.0,
                ..ZzddsFilterValue::ZERO
            };
            true
        }
    }
}

unsafe extern "C" fn trampoline_get_field<T: TopicType>(
    payload: *const u8,
    payload_len: usize,
    field: *const c_char,
    field_len: usize,
    out: *mut ZzddsFilterValue,
    scratch: *mut u8,
    scratch_len: usize,
) -> bool {
    if field.is_null() || out.is_null() {
        return false;
    }
    let res = ::std::panic::catch_unwind(::std::panic::AssertUnwindSafe(|| {
        let slice = if payload.is_null() || payload_len == 0 {
            &[][..]
        } else {
            ::core::slice::from_raw_parts(payload, payload_len)
        };
        let fname_bytes = ::core::slice::from_raw_parts(field as *const u8, field_len);
        let Ok(fname) = ::core::str::from_utf8(fname_bytes) else {
            return false;
        };
        match T::get_field_from_cdr(slice, fname) {
            Ok(Some(fv)) => write_filter_value_into_scratch(fv, out, scratch, scratch_len),
            _ => false,
        }
    }));
    res.unwrap_or(false)
}

fn batch_callback<T: TopicType>() -> Option<ZzddsGetFieldsFromCdrFn> {
    T::GET_FIELDS_FROM_CDR.map(|_| trampoline_get_fields::<T> as ZzddsGetFieldsFromCdrFn)
}

// The C caller owns the payload, names, and disjoint scratch buffers for
// this call. No Rust references or owned strings cross the ABI boundary.
unsafe extern "C" fn trampoline_get_fields<T: TopicType>(
    _: *mut c_void,
    payload: *const u8,
    payload_len: usize,
    fields: *mut ZzddsFilterField,
    count: usize,
) -> bool {
    // Match FieldPlan.capacity. A larger future plan can retry scalar reads.
    const MAX_FIELDS: usize = 8;
    if fields.is_null() || count > MAX_FIELDS || payload.is_null() {
        return false;
    }
    ::std::panic::catch_unwind(::std::panic::AssertUnwindSafe(|| {
        let Some(project) = T::GET_FIELDS_FROM_CDR else { return false };
        let payload = ::core::slice::from_raw_parts(payload, payload_len);
        let slots = ::core::slice::from_raw_parts_mut(fields, count);
        let mut batch = [const { FilterField { name: "", value: None } }; MAX_FIELDS];
        let batch = &mut batch[..count];
        for (field, slot) in batch.iter_mut().zip(slots.iter()) {
            if slot.name.is_null() {
                return false;
            }
            let bytes = ::core::slice::from_raw_parts(slot.name.cast::<u8>(), slot.name_len);
            let Ok(name) = ::core::str::from_utf8(bytes) else { return false };
            field.name = name;
        }
        if project(payload, batch).is_err() {
            return false;
        }
        for (field, slot) in batch.iter_mut().zip(slots) {
            // Slots start at MISSING. A string that does not fit stays missing.
            if let Some(value) = field.value.take() {
                write_filter_value_into_scratch(value, &mut slot.value, slot.scratch, slot.scratch_len);
            }
        }
        true
    })).unwrap_or(false)
}

/// Register TypeSupport (key hash, key projection, and CFT field extraction) for
/// `T` on `participant` under `type_name`.
pub fn register_type_support<T: TopicType>(
    participant: &impl DDS::DomainParticipantHandle,
    type_name: &str,
) -> DDS::ReturnCode_t {
    let raw_dp = participant.as_DDS_DomainParticipant_raw();
    if raw_dp.is_null() {
        return DDS::RETCODE_ALREADY_DELETED;
    }
    let Ok(c_name) = CString::new(type_name) else {
        return DDS::RETCODE_BAD_PARAMETER;
    };
    let kh_fn: Option<ZzddsComputeKeyHashFn> = if T::HAS_KEY {
        Some(trampoline_key_hash::<T>)
    } else {
        None
    };
    let kh_ko_fn: Option<ZzddsComputeKeyHashFn> = if T::HAS_KEY {
        Some(trampoline_key_hash_key_only::<T>)
    } else {
        None
    };
    let rc = unsafe {
        zzdds_register_type_support_batch(
            raw_dp,
            c_name.as_ptr(),
            kh_fn,
            kh_ko_fn,
            Some(trampoline_get_field::<T>),
            batch_callback::<T>(),
        )
    };
    if rc == DDS::RETCODE_OK && T::HAS_KEY {
        let _ = unsafe {
            zzdds_set_key_projection(
                raw_dp,
                c_name.as_ptr(),
                Some(trampoline_project_key::<T>),
                ::core::ptr::null_mut(),
                None,
            )
        };
    }
    rc
}

/// Copy a type's XTypes TypeInformation and TypeObjects, as zidl generates
/// them, into `participant`, which announces and serves them.
pub fn register_type_metadata(
    participant: &impl DDS::DomainParticipantHandle,
    type_name: &str,
    type_information: &[u8],
    type_objects: &[u8],
) -> DDS::ReturnCode_t {
    let raw_dp = participant.as_DDS_DomainParticipant_raw();
    if raw_dp.is_null() {
        return DDS::RETCODE_ALREADY_DELETED;
    }
    let Ok(c_name) = CString::new(type_name) else {
        return DDS::RETCODE_BAD_PARAMETER;
    };
    unsafe {
        zzdds_register_type_metadata(
            raw_dp,
            c_name.as_ptr(),
            type_information.as_ptr(),
            type_information.len(),
            type_objects.as_ptr(),
            type_objects.len(),
        )
    }
}

/// Register checked TypeSupport (validating complete ALIVE payloads and key-only
/// lifecycle payloads before protocol/history admission) for `T` on `participant`.
pub fn register_type_support_checked<T: TopicType>(
    participant: &impl DDS::DomainParticipantHandle,
    type_name: &str,
) -> DDS::ReturnCode_t {
    let raw_dp = participant.as_DDS_DomainParticipant_raw();
    if raw_dp.is_null() {
        return DDS::RETCODE_ALREADY_DELETED;
    }
    let Ok(c_name) = CString::new(type_name) else {
        return DDS::RETCODE_BAD_PARAMETER;
    };
    let rc = unsafe {
        zzdds_register_type_support_checked_batch(
            raw_dp,
            c_name.as_ptr(),
            Some(trampoline_process_sample::<T>),
            if T::HAS_KEY { 1 } else { 0 },
            Some(trampoline_get_field::<T>),
            batch_callback::<T>(),
        )
    };
    if rc == DDS::RETCODE_OK && T::HAS_KEY {
        let _ = unsafe {
            zzdds_set_key_projection(
                raw_dp,
                c_name.as_ptr(),
                Some(trampoline_project_key::<T>),
                ::core::ptr::null_mut(),
                None,
            )
        };
    }
    rc
}

// ── Zero-copy WriterLoanGuard ────────────────────────────────────────────────

/// Borrow-checked guard over a loaned `DDS::DataWriter` write buffer.
///
/// The mutable slice returned by [`WriterLoanGuard::payload_mut`] is statically
/// bound to `&mut self`, preventing any slice from escaping past [`publish`] or
/// [`cancel`]/[`Drop`]. If dropped without publishing, `Drop` automatically
/// returns the unconsumed loan via `DDS_DataWriter_return_loan_raw`.
#[derive(Debug)]
pub struct WriterLoanGuard<'w> {
    writer_raw: *mut c_void,
    seq: dcps_ffi::CSeq<u8>,
    active: bool,
    _borrow: PhantomData<&'w ()>,
    _not_send_sync: PhantomData<*mut ()>,
}

/// Borrow a `size`-byte zero-copy write buffer directly from `writer`.
pub fn loan_raw<'w>(
    writer: &'w impl DDS::DataWriterHandle,
    size: usize,
) -> Result<WriterLoanGuard<'w>, DDS::ReturnCode_t> {
    let raw_w = writer.as_DDS_DataWriter_raw();
    if raw_w.is_null() {
        return Err(DDS::RETCODE_ALREADY_DELETED);
    }
    let size_u32 = u32::try_from(size).map_err(|_| DDS::RETCODE_BAD_PARAMETER)?;
    let mut seq = dcps_ffi::CSeq::<u8>::empty();
    let rc = unsafe { dcps_ffi::DDS_DataWriter_loan_raw(raw_w, size_u32, &mut seq) };
    if rc != DDS::RETCODE_OK {
        return Err(rc);
    }
    Ok(WriterLoanGuard {
        writer_raw: raw_w,
        seq,
        active: true,
        _borrow: PhantomData,
        _not_send_sync: PhantomData,
    })
}

impl<'w> WriterLoanGuard<'w> {
    #[inline]
    pub fn len(&self) -> usize {
        self.seq._length as usize
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.seq._length == 0
    }

    /// Borrow the loaned write buffer immutably.
    #[inline]
    pub fn payload(&self) -> &[u8] {
        if self.seq._buffer.is_null() || self.seq._length == 0 {
            &[]
        } else {
            unsafe { ::core::slice::from_raw_parts(self.seq._buffer, self.seq._length as usize) }
        }
    }

    /// Borrow the loaned write buffer mutably to serialize directly in place
    /// (for example via `zidl_cdr::CdrWriter::new_fixed(loan.payload_mut(), ...)`).
    #[inline]
    pub fn payload_mut(&mut self) -> &mut [u8] {
        if self.seq._buffer.is_null() || self.seq._length == 0 {
            &mut []
        } else {
            unsafe {
                ::core::slice::from_raw_parts_mut(self.seq._buffer, self.seq._length as usize)
            }
        }
    }

    /// Publish this loaned buffer with full control over write kind and source timestamp.
    ///
    /// If `publish_loan_raw` rejects the call without consuming the buffer
    /// (for example, an invalid write kind), `Err((rc, Some(self)))` is returned
    /// so the caller may inspect the error, retry, or drop/cancel the loan cleanly.
    /// If the buffer was consumed on error, `Err((rc, None))` is returned.
    pub fn publish(
        mut self,
        key_hash: Option<[u8; 16]>,
        handle: DDS::InstanceHandle_t,
        kind: DDS::WriteKind,
        timestamp: DDS::Time_t,
    ) -> Result<(), (DDS::ReturnCode_t, Option<Self>)> {
        let mut kh = key_hash.unwrap_or([0u8; 16]);
        let kh_seq = dcps_ffi::CSeq {
            _maximum: 16,
            _length: 16,
            _buffer: kh.as_mut_ptr(),
            _release: false,
        };
        let ts = dcps_ffi::C_DDS_Time_t {
            sec: timestamp.sec,
            nanosec: timestamp.nanosec,
        };
        let rc = unsafe {
            dcps_ffi::DDS_DataWriter_publish_loan_raw(
                self.writer_raw,
                &mut self.seq,
                &kh_seq,
                handle,
                kind.as_raw(),
                &ts,
            )
        };
        if self.seq._buffer.is_null() {
            self.active = false;
        }
        if rc == DDS::RETCODE_OK {
            self.active = false;
            Ok(())
        } else if self.active {
            Err((rc, Some(self)))
        } else {
            Err((rc, None))
        }
    }

    /// Convenience wrapper publishing an ALIVE sample with current-clock timestamp.
    pub fn publish_alive(
        self,
        key_hash: Option<[u8; 16]>,
        handle: DDS::InstanceHandle_t,
    ) -> Result<(), (DDS::ReturnCode_t, Option<Self>)> {
        self.publish(key_hash, handle, DDS::WriteKind::ALIVE_WRITE_KIND, TIME_INVALID)
    }

    /// Cancel and return this loan without publishing.
    pub fn cancel(mut self) -> DDS::ReturnCode_t {
        if !self.active {
            return DDS::RETCODE_OK;
        }
        let rc = unsafe { dcps_ffi::DDS_DataWriter_return_loan_raw(self.writer_raw, &mut self.seq) };
        if rc == DDS::RETCODE_OK || self.seq._buffer.is_null() {
            self.active = false;
        }
        rc
    }
}

impl Drop for WriterLoanGuard<'_> {
    fn drop(&mut self) {
        if self.active {
            let _ = unsafe { dcps_ffi::DDS_DataWriter_return_loan_raw(self.writer_raw, &mut self.seq) };
            self.active = false;
        }
    }
}

/// Loan a buffer of `payload.len()` bytes, copy `payload` into it, and publish.
pub fn write_via_loan(
    writer: &impl DDS::DataWriterHandle,
    payload: &[u8],
    key_hash: Option<[u8; 16]>,
    handle: DDS::InstanceHandle_t,
    kind: DDS::WriteKind,
    timestamp: DDS::Time_t,
) -> DDS::ReturnCode_t {
    let mut loan = match loan_raw(writer, payload.len()) {
        Ok(l) => l,
        Err(rc) => return rc,
    };
    if !payload.is_empty() {
        loan.payload_mut().copy_from_slice(payload);
    }
    match loan.publish(key_hash, handle, kind, timestamp) {
        Ok(()) => DDS::RETCODE_OK,
        Err((rc, maybe_loan)) => {
            if let Some(l) = maybe_loan {
                let _ = l.cancel();
            }
            rc
        }
    }
}

/// Write a pre-serialized CDR payload via `DDS_DataWriter_write_raw`.
pub fn write_raw(
    writer: &impl DDS::DataWriterHandle,
    key_hash: Option<[u8; 16]>,
    handle: DDS::InstanceHandle_t,
    payload: &[u8],
    kind: DDS::WriteKind,
    timestamp: DDS::Time_t,
) -> DDS::ReturnCode_t {
    let raw_w = writer.as_DDS_DataWriter_raw();
    if raw_w.is_null() {
        return DDS::RETCODE_ALREADY_DELETED;
    }
    let Ok(plen) = u32::try_from(payload.len()) else {
        return DDS::RETCODE_BAD_PARAMETER;
    };
    let mut kh = key_hash.unwrap_or([0u8; 16]);
    let kh_seq = dcps_ffi::CSeq {
        _maximum: 16,
        _length: 16,
        _buffer: kh.as_mut_ptr(),
        _release: false,
    };
    let p_seq = dcps_ffi::CSeq {
        _maximum: plen,
        _length: plen,
        _buffer: if plen == 0 {
            ::core::ptr::null_mut()
        } else {
            payload.as_ptr() as *mut u8
        },
        _release: false,
    };
    let ts = dcps_ffi::C_DDS_Time_t {
        sec: timestamp.sec,
        nanosec: timestamp.nanosec,
    };
    unsafe {
        dcps_ffi::DDS_DataWriter_write_raw(raw_w, &kh_seq, handle, &p_seq, kind.as_raw(), &ts)
    }
}

// ── Zero-copy RawLoanGuard ───────────────────────────────────────────────────

/// Borrow-checked guard over a `DDS::DataReader` raw-loan batch (`cdr_payloads`,
/// `key_hashes`, and `sample_infos`), released together via `return_loan_raw`
/// (or `return_loan_raw_failed`).
///
/// Every `&[u8]` slice returned by [`RawLoanGuard::payload`] borrows `&self`,
/// so Rust's borrow checker statically forbids any slice from outliving the loan.
pub struct RawLoanGuard<'r> {
    reader_raw: *mut c_void,
    payloads: dcps_ffi::CSeq<dcps_ffi::CSeq<u8>>,
    key_hashes: dcps_ffi::CSeq<u8>,
    infos: dcps_ffi::CSeq<dcps_ffi::C_DDS_SampleInfo>,
    active: bool,
    _borrow: PhantomData<&'r ()>,
    _not_send_sync: PhantomData<*mut ()>,
}

impl fmt::Debug for RawLoanGuard<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("RawLoanGuard")
            .field("len", &self.len())
            .field("active", &self.active)
            .finish()
    }
}

/// Take or read a zero-copy raw loan batch from `reader`.
#[allow(clippy::too_many_arguments)]
pub fn take_raw_loan<'r>(
    reader: &'r impl DDS::DataReaderHandle,
    handle: DDS::InstanceHandle_t,
    condition: Option<&impl DDS::ReadConditionHandle>,
    sample_states: DDS::SampleStateMask,
    view_states: DDS::ViewStateMask,
    instance_states: DDS::InstanceStateMask,
    max_samples: i32,
    next_instance: bool,
    read_only: bool,
) -> Result<RawLoanGuard<'r>, DDS::ReturnCode_t> {
    let raw_r = reader.as_DDS_DataReader_raw();
    if raw_r.is_null() {
        return Err(DDS::RETCODE_ALREADY_DELETED);
    }
    let raw_cond = match condition {
        Some(c) => {
            let p = c.as_DDS_ReadCondition_raw();
            if p.is_null() {
                return Err(DDS::RETCODE_ALREADY_DELETED);
            }
            p
        }
        None => ::core::ptr::null_mut(),
    };
    let mut payloads = dcps_ffi::CSeq::<dcps_ffi::CSeq<u8>>::empty();
    let mut key_hashes = dcps_ffi::CSeq::<u8>::empty();
    let mut infos = dcps_ffi::CSeq::<dcps_ffi::C_DDS_SampleInfo>::empty();

    let rc = unsafe {
        if next_instance {
            if read_only {
                dcps_ffi::DDS_DataReader_read_next_instance_raw(
                    raw_r,
                    &mut payloads,
                    &mut key_hashes,
                    &mut infos,
                    handle,
                    raw_cond,
                    sample_states,
                    view_states,
                    instance_states,
                    max_samples,
                )
            } else {
                dcps_ffi::DDS_DataReader_take_next_instance_raw(
                    raw_r,
                    &mut payloads,
                    &mut key_hashes,
                    &mut infos,
                    handle,
                    raw_cond,
                    sample_states,
                    view_states,
                    instance_states,
                    max_samples,
                )
            }
        } else if read_only {
            dcps_ffi::DDS_DataReader_read_raw(
                raw_r,
                &mut payloads,
                &mut key_hashes,
                &mut infos,
                handle,
                raw_cond,
                sample_states,
                view_states,
                instance_states,
                max_samples,
            )
        } else {
            dcps_ffi::DDS_DataReader_take_raw(
                raw_r,
                &mut payloads,
                &mut key_hashes,
                &mut infos,
                handle,
                raw_cond,
                sample_states,
                view_states,
                instance_states,
                max_samples,
            )
        }
    };
    if rc != DDS::RETCODE_OK {
        return Err(rc);
    }
    Ok(RawLoanGuard {
        reader_raw: raw_r,
        payloads,
        key_hashes,
        infos,
        active: true,
        _borrow: PhantomData,
        _not_send_sync: PhantomData,
    })
}

impl<'r> RawLoanGuard<'r> {
    #[inline]
    pub fn len(&self) -> usize {
        if self.active {
            self.payloads._length as usize
        } else {
            0
        }
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// Borrow the zero-copy CDR payload slice for sample `index`.
    #[inline]
    pub fn payload(&self, index: usize) -> Option<&[u8]> {
        if !self.active || index >= self.payloads._length as usize || self.payloads._buffer.is_null() {
            return None;
        }
        unsafe {
            let entry = &*self.payloads._buffer.add(index);
            if entry._buffer.is_null() || entry._length == 0 {
                Some(&[])
            } else {
                Some(::core::slice::from_raw_parts(entry._buffer, entry._length as usize))
            }
        }
    }

    /// Return the 16-byte RTPS key hash for sample `index`.
    #[inline]
    pub fn key_hash(&self, index: usize) -> Option<[u8; 16]> {
        if !self.active || index >= self.payloads._length as usize {
            return None;
        }
        let off = index.checked_mul(16)?;
        let end = off.checked_add(16)?;
        if self.key_hashes._buffer.is_null() || end > self.key_hashes._length as usize {
            return Some([0u8; 16]);
        }
        let mut out = [0u8; 16];
        unsafe {
            ::core::ptr::copy_nonoverlapping(self.key_hashes._buffer.add(off), out.as_mut_ptr(), 16);
        }
        Some(out)
    }

    /// Return the `DDS::SampleInfo` metadata for sample `index`.
    #[inline]
    pub fn info(&self, index: usize) -> Option<DDS::SampleInfo> {
        if !self.active || index >= self.infos._length as usize || self.infos._buffer.is_null() {
            return None;
        }
        unsafe { Some(dcps_ffi::from_c_DDS_SampleInfo(&*self.infos._buffer.add(index))) }
    }

    /// Explicitly return the loan to the reader and report the native `ReturnCode_t`.
    pub fn return_loan(mut self) -> DDS::ReturnCode_t {
        if !self.active {
            return DDS::RETCODE_OK;
        }
        let rc = unsafe {
            dcps_ffi::DDS_DataReader_return_loan_raw(
                self.reader_raw,
                &mut self.payloads,
                &mut self.key_hashes,
                &mut self.infos,
            )
        };
        if rc == DDS::RETCODE_OK {
            self.active = false;
        }
        rc
    }

    /// Return the loan while marking samples whose decode failed (one byte per
    /// sample in `failed_mask`, non-zero for failed).
    pub fn return_loan_failed(mut self, failed_mask: &[u8]) -> DDS::ReturnCode_t {
        if !self.active {
            return DDS::RETCODE_OK;
        }
        let Ok(flen) = u32::try_from(failed_mask.len()) else {
            return DDS::RETCODE_BAD_PARAMETER;
        };
        let fseq = dcps_ffi::CSeq {
            _maximum: flen,
            _length: flen,
            _buffer: if flen == 0 {
                ::core::ptr::null_mut()
            } else {
                failed_mask.as_ptr() as *mut u8
            },
            _release: false,
        };
        let rc = unsafe {
            dcps_ffi::DDS_DataReader_return_loan_raw_failed(
                self.reader_raw,
                &mut self.payloads,
                &mut self.key_hashes,
                &mut self.infos,
                &fseq,
            )
        };
        if rc == DDS::RETCODE_OK {
            self.active = false;
        }
        rc
    }
}

impl Drop for RawLoanGuard<'_> {
    fn drop(&mut self) {
        if self.active {
            let _ = unsafe {
                dcps_ffi::DDS_DataReader_return_loan_raw(
                    self.reader_raw,
                    &mut self.payloads,
                    &mut self.key_hashes,
                    &mut self.infos,
                )
            };
            self.active = false;
        }
    }
}

// ── Instance key helpers ─────────────────────────────────────────────────────

pub fn register_instance_raw(
    writer: &impl DDS::DataWriterHandle,
    key_hash: Option<[u8; 16]>,
    key_cdr: Option<&[u8]>,
) -> DDS::InstanceHandle_t {
    let raw_w = writer.as_DDS_DataWriter_raw();
    if raw_w.is_null() {
        return DDS::HANDLE_NIL;
    }
    let kh = key_hash.unwrap_or([0u8; 16]);
    let (cdr_ptr, cdr_len) = match key_cdr {
        Some(s) if !s.is_empty() => (s.as_ptr(), s.len()),
        _ => (::core::ptr::null(), 0),
    };
    unsafe { zzdds_register_instance_raw(raw_w, kh.as_ptr(), cdr_ptr, cdr_len) }
}

pub fn get_key_value_writer_raw(
    writer: &impl DDS::DataWriterHandle,
    handle: DDS::InstanceHandle_t,
) -> Result<(Vec<u8>, bool), DDS::ReturnCode_t> {
    let raw_w = writer.as_DDS_DataWriter_raw();
    if raw_w.is_null() {
        return Err(DDS::RETCODE_ALREADY_DELETED);
    }
    get_key_value_common(raw_w, true, handle)
}

pub fn get_key_value_reader_raw(
    reader: &impl DDS::DataReaderHandle,
    handle: DDS::InstanceHandle_t,
) -> Result<(Vec<u8>, bool), DDS::ReturnCode_t> {
    let raw_r = reader.as_DDS_DataReader_raw();
    if raw_r.is_null() {
        return Err(DDS::RETCODE_ALREADY_DELETED);
    }
    get_key_value_common(raw_r, false, handle)
}

fn get_key_value_common(
    raw: *mut c_void,
    is_writer: bool,
    handle: DDS::InstanceHandle_t,
) -> Result<(Vec<u8>, bool), DDS::ReturnCode_t> {
    let mut buf = vec![0u8; 256];
    let mut len: usize = 0;
    let mut key_only: c_int = 0;
    loop {
        let rc = unsafe {
            if is_writer {
                zzdds_get_key_value_writer(
                    raw,
                    handle,
                    buf.as_mut_ptr(),
                    buf.len(),
                    &mut len,
                    &mut key_only,
                )
            } else {
                zzdds_get_key_value_reader(
                    raw,
                    handle,
                    buf.as_mut_ptr(),
                    buf.len(),
                    &mut len,
                    &mut key_only,
                )
            }
        };
        if rc == DDS::RETCODE_OK {
            buf.truncate(len);
            return Ok((buf, key_only != 0));
        }
        if rc == DDS::RETCODE_PRECONDITION_NOT_MET && len > buf.len() {
            buf.resize(len, 0);
            continue;
        }
        return Err(rc);
    }
}

pub fn lookup_instance_writer_raw(
    writer: &impl DDS::DataWriterHandle,
    key_hash: Option<[u8; 16]>,
) -> DDS::InstanceHandle_t {
    let raw_w = writer.as_DDS_DataWriter_raw();
    if raw_w.is_null() {
        return DDS::HANDLE_NIL;
    }
    let kh = key_hash.unwrap_or([0u8; 16]);
    unsafe { zzdds_lookup_instance_writer(raw_w, kh.as_ptr()) }
}

pub fn lookup_instance_reader_raw(
    reader: &impl DDS::DataReaderHandle,
    key_hash: Option<[u8; 16]>,
) -> DDS::InstanceHandle_t {
    let raw_r = reader.as_DDS_DataReader_raw();
    if raw_r.is_null() {
        return DDS::HANDLE_NIL;
    }
    let kh = key_hash.unwrap_or([0u8; 16]);
    unsafe { zzdds_lookup_instance_reader(raw_r, kh.as_ptr()) }
}

// ── Generic TypedDataWriter<T> & TypedDataReader<T> ──────────────────────────

/// Typed DDS DataWriter wrapper using zero-copy `loan_raw` + `FixedOutput`
/// serialization directly into the writer's loaned buffer.
#[derive(Clone, Debug)]
pub struct TypedDataWriter<T: TopicType> {
    writer: DDS::DataWriter,
    xcdr_version: XcdrVersion,
    _marker: PhantomData<fn(&T)>,
}

impl<T: TopicType> TypedDataWriter<T> {
    /// Writes what `writer` offers, fixed at its creation.
    pub fn new(writer: DDS::DataWriter) -> Self {
        let xcdr_version = if writer.get_data_representation() == DDS::XCDR2_DATA_REPRESENTATION {
            XcdrVersion::Xcdr2
        } else {
            XcdrVersion::Xcdr1
        };
        Self {
            writer,
            xcdr_version,
            _marker: PhantomData,
        }
    }

    pub fn writer(&self) -> &DDS::DataWriter {
        &self.writer
    }

    /// The XCDR version it writes: XCDR2 if its writer offers XCDR2, else
    /// XCDR1.
    pub fn xcdr_version(&self) -> XcdrVersion {
        self.xcdr_version
    }

    fn write_loaned(
        &self,
        value: &T,
        key_only: bool,
        handle: DDS::InstanceHandle_t,
        kind: DDS::WriteKind,
        timestamp: DDS::Time_t,
    ) -> DDS::ReturnCode_t {
        let mut counter = CdrWriter::new_counting(self.xcdr_version, ByteOrder::Little);
        if counter.write_encap(T::EXTENSIBILITY).is_err() {
            return DDS::RETCODE_ERROR;
        }
        let ser_res = if key_only {
            value.serialize_key(&mut counter)
        } else {
            value.serialize(&mut counter)
        };
        if ser_res.is_err() {
            return DDS::RETCODE_ERROR;
        }
        let exact_len = counter.len();

        let kh = if T::HAS_KEY {
            match value.compute_key_hash() {
                Ok(h) => Some(h),
                Err(_) => return DDS::RETCODE_ERROR,
            }
        } else {
            None
        };

        let mut loan = match loan_raw(&self.writer, exact_len) {
            Ok(l) => l,
            Err(rc) => return rc,
        };
        {
            let mut fw = CdrWriter::new_fixed(loan.payload_mut(), self.xcdr_version, ByteOrder::Little);
            if fw.write_encap(T::EXTENSIBILITY).is_err() {
                let _ = loan.cancel();
                return DDS::RETCODE_ERROR;
            }
            let r = if key_only {
                value.serialize_key(&mut fw)
            } else {
                value.serialize(&mut fw)
            };
            if r.is_err() {
                let _ = loan.cancel();
                return DDS::RETCODE_ERROR;
            }
        }
        match loan.publish(kh, handle, kind, timestamp) {
            Ok(()) => DDS::RETCODE_OK,
            Err((rc, maybe_loan)) => {
                if let Some(l) = maybe_loan {
                    let _ = l.cancel();
                }
                rc
            }
        }
    }

    pub fn write(&self, value: &T, handle: DDS::InstanceHandle_t) -> DDS::ReturnCode_t {
        self.write_loaned(value, false, handle, DDS::WriteKind::ALIVE_WRITE_KIND, TIME_INVALID)
    }

    pub fn dispose(&self, key: &T, handle: DDS::InstanceHandle_t) -> DDS::ReturnCode_t {
        self.write_loaned(key, true, handle, DDS::WriteKind::DISPOSE_WRITE_KIND, TIME_INVALID)
    }

    pub fn unregister(&self, key: &T, handle: DDS::InstanceHandle_t) -> DDS::ReturnCode_t {
        self.write_loaned(key, true, handle, DDS::WriteKind::UNREGISTER_WRITE_KIND, TIME_INVALID)
    }

    pub fn unregister_instance(&self, key: &T, handle: DDS::InstanceHandle_t) -> DDS::ReturnCode_t {
        self.unregister(key, handle)
    }

    pub fn write_w_timestamp(
        &self,
        value: &T,
        handle: DDS::InstanceHandle_t,
        timestamp: DDS::Time_t,
    ) -> DDS::ReturnCode_t {
        self.write_loaned(value, false, handle, DDS::WriteKind::ALIVE_WRITE_KIND, timestamp)
    }

    pub fn dispose_w_timestamp(
        &self,
        key: &T,
        handle: DDS::InstanceHandle_t,
        timestamp: DDS::Time_t,
    ) -> DDS::ReturnCode_t {
        self.write_loaned(key, true, handle, DDS::WriteKind::DISPOSE_WRITE_KIND, timestamp)
    }

    pub fn unregister_w_timestamp(
        &self,
        key: &T,
        handle: DDS::InstanceHandle_t,
        timestamp: DDS::Time_t,
    ) -> DDS::ReturnCode_t {
        self.write_loaned(key, true, handle, DDS::WriteKind::UNREGISTER_WRITE_KIND, timestamp)
    }

    pub fn register_instance(&self, key: &T) -> DDS::InstanceHandle_t {
        let kh = if T::HAS_KEY {
            match key.compute_key_hash() {
                Ok(h) => Some(h),
                Err(_) => return DDS::HANDLE_NIL,
            }
        } else {
            None
        };
        let mut w = CdrWriter::new(self.xcdr_version, ByteOrder::Little);
        if w.write_encap(T::EXTENSIBILITY).is_err() || key.serialize_key(&mut w).is_err() {
            return DDS::HANDLE_NIL;
        }
        let key_bytes = w.into_bytes();
        register_instance_raw(&self.writer, kh, Some(&key_bytes))
    }

    pub fn register_instance_w_timestamp(
        &self,
        key: &T,
        _timestamp: DDS::Time_t,
    ) -> DDS::InstanceHandle_t {
        self.register_instance(key)
    }

    pub fn get_key_value(
        &self,
        key_holder: &mut T,
        handle: DDS::InstanceHandle_t,
    ) -> DDS::ReturnCode_t {
        let (payload, key_only) = match get_key_value_writer_raw(&self.writer, handle) {
            Ok(v) => v,
            Err(rc) => return rc,
        };
        let Ok(mut r) = CdrReader::from_bytes(&payload) else {
            return DDS::RETCODE_ERROR;
        };
        let decoded = if key_only {
            T::deserialize_key(&mut r)
        } else {
            T::deserialize_keys_from_sample(&mut r)
        };
        match decoded {
            Ok(val) => {
                key_holder.copy_key_fields_from(&val);
                DDS::RETCODE_OK
            }
            Err(_) => DDS::RETCODE_ERROR,
        }
    }

    pub fn lookup_instance(&self, key: &T) -> DDS::InstanceHandle_t {
        let kh = if T::HAS_KEY {
            match key.compute_key_hash() {
                Ok(h) => Some(h),
                Err(_) => return DDS::HANDLE_NIL,
            }
        } else {
            None
        };
        lookup_instance_writer_raw(&self.writer, kh)
    }
}

/// Typed DDS DataReader wrapper deserializing zero-copy directly from `RawLoanGuard`
/// slices and returning failed-decode masks via `return_loan_raw_failed`.
#[derive(Clone, Debug)]
pub struct TypedDataReader<T: TopicType> {
    reader: DDS::DataReader,
    _marker: PhantomData<fn() -> T>,
}

impl<T: TopicType> TypedDataReader<T> {
    pub fn new(reader: DDS::DataReader) -> Self {
        Self {
            reader,
            _marker: PhantomData,
        }
    }

    pub fn reader(&self) -> &DDS::DataReader {
        &self.reader
    }

    fn decode_sample(payload: &[u8], info: DDS::SampleInfo) -> Result<Sample<T>, CdrError> {
        let valid = info.valid_data;
        let data = if !valid && payload.is_empty() {
            T::default()
        } else {
            let mut r = CdrReader::from_bytes(payload)?;
            if valid {
                T::deserialize(&mut r)?
            } else {
                T::deserialize_key(&mut r)?
            }
        };
        Ok(Sample {
            data,
            instance_handle: info.instance_handle,
            valid_data: valid,
            instance_state: info.instance_state,
            info,
        })
    }

    fn decode_one(loan: RawLoanGuard<'_>) -> Result<Option<Sample<T>>, ReadError> {
        if loan.is_empty() {
            let _ = loan.return_loan();
            return Ok(None);
        }
        let payload = loan.payload(0).unwrap_or(&[]);
        let info = loan.info(0).unwrap_or_default();
        match Self::decode_sample(payload, info) {
            Ok(sample) => {
                let _ = loan.return_loan();
                Ok(Some(sample))
            }
            Err(err) => {
                let _ = loan.return_loan_failed(&[1]);
                Err(ReadError::Cdr(err))
            }
        }
    }

    fn decode_batch(loan: RawLoanGuard<'_>) -> Result<Vec<Sample<T>>, BatchReadError<T>> {
        let n = loan.len();
        if n == 0 {
            let _ = loan.return_loan();
            return Ok(Vec::new());
        }
        let mut out = Vec::with_capacity(n);
        let mut failed: Option<Vec<u8>> = None;
        let mut failures: Vec<SampleDecodeFailure> = Vec::new();

        for i in 0..n {
            let payload = loan.payload(i).unwrap_or(&[]);
            let info = loan.info(i).unwrap_or_default();
            match Self::decode_sample(payload, info.clone()) {
                Ok(sample) => out.push(sample),
                Err(err) => {
                    let mask = failed.get_or_insert_with(|| vec![0u8; n]);
                    mask[i] = 1;
                    failures.push(SampleDecodeFailure {
                        index: i,
                        info,
                        error: err,
                    });
                }
            }
        }
        if let Some(mask) = failed {
            let _ = loan.return_loan_failed(&mask);
        } else {
            let _ = loan.return_loan();
        }
        if !failures.is_empty() {
            return Err(BatchReadError::PartialDecode {
                samples: out,
                failures,
            });
        }
        Ok(out)
    }

    pub fn take(&self) -> Result<Option<Sample<T>>, ReadError> {
        match take_raw_loan(
            &self.reader,
            DDS::HANDLE_NIL,
            None::<&DDS::ReadCondition>,
            DDS::ANY_SAMPLE_STATE,
            DDS::ANY_VIEW_STATE,
            DDS::ANY_INSTANCE_STATE,
            1,
            false,
            false,
        ) {
            Ok(loan) => Self::decode_one(loan),
            Err(rc) if rc == DDS::RETCODE_NO_DATA => Ok(None),
            Err(rc) => Err(ReadError::Dds(rc)),
        }
    }

    pub fn read(&self) -> Result<Option<Sample<T>>, ReadError> {
        match take_raw_loan(
            &self.reader,
            DDS::HANDLE_NIL,
            None::<&DDS::ReadCondition>,
            DDS::ANY_SAMPLE_STATE,
            DDS::ANY_VIEW_STATE,
            DDS::ANY_INSTANCE_STATE,
            1,
            false,
            true,
        ) {
            Ok(loan) => Self::decode_one(loan),
            Err(rc) if rc == DDS::RETCODE_NO_DATA => Ok(None),
            Err(rc) => Err(ReadError::Dds(rc)),
        }
    }

    pub fn take_next_instance(
        &self,
        prev_handle: DDS::InstanceHandle_t,
    ) -> Result<Option<Sample<T>>, ReadError> {
        match take_raw_loan(
            &self.reader,
            prev_handle,
            None::<&DDS::ReadCondition>,
            DDS::ANY_SAMPLE_STATE,
            DDS::ANY_VIEW_STATE,
            DDS::ANY_INSTANCE_STATE,
            1,
            true,
            false,
        ) {
            Ok(loan) => Self::decode_one(loan),
            Err(rc) if rc == DDS::RETCODE_NO_DATA => Ok(None),
            Err(rc) => Err(ReadError::Dds(rc)),
        }
    }

    pub fn read_next_instance(
        &self,
        prev_handle: DDS::InstanceHandle_t,
    ) -> Result<Option<Sample<T>>, ReadError> {
        match take_raw_loan(
            &self.reader,
            prev_handle,
            None::<&DDS::ReadCondition>,
            DDS::ANY_SAMPLE_STATE,
            DDS::ANY_VIEW_STATE,
            DDS::ANY_INSTANCE_STATE,
            1,
            true,
            true,
        ) {
            Ok(loan) => Self::decode_one(loan),
            Err(rc) if rc == DDS::RETCODE_NO_DATA => Ok(None),
            Err(rc) => Err(ReadError::Dds(rc)),
        }
    }

    pub fn take_n(
        &self,
        max_samples: i32,
        sample_states: DDS::SampleStateMask,
        view_states: DDS::ViewStateMask,
        instance_states: DDS::InstanceStateMask,
    ) -> Result<Vec<Sample<T>>, BatchReadError<T>> {
        match take_raw_loan(
            &self.reader,
            DDS::HANDLE_NIL,
            None::<&DDS::ReadCondition>,
            sample_states,
            view_states,
            instance_states,
            max_samples,
            false,
            false,
        ) {
            Ok(loan) => Self::decode_batch(loan),
            Err(rc) if rc == DDS::RETCODE_NO_DATA => Ok(Vec::new()),
            Err(rc) => Err(BatchReadError::Dds(rc)),
        }
    }

    pub fn read_n(
        &self,
        max_samples: i32,
        sample_states: DDS::SampleStateMask,
        view_states: DDS::ViewStateMask,
        instance_states: DDS::InstanceStateMask,
    ) -> Result<Vec<Sample<T>>, BatchReadError<T>> {
        match take_raw_loan(
            &self.reader,
            DDS::HANDLE_NIL,
            None::<&DDS::ReadCondition>,
            sample_states,
            view_states,
            instance_states,
            max_samples,
            false,
            true,
        ) {
            Ok(loan) => Self::decode_batch(loan),
            Err(rc) if rc == DDS::RETCODE_NO_DATA => Ok(Vec::new()),
            Err(rc) => Err(BatchReadError::Dds(rc)),
        }
    }

    pub fn take_instance(
        &self,
        instance_handle: DDS::InstanceHandle_t,
        max_samples: i32,
        sample_states: DDS::SampleStateMask,
        view_states: DDS::ViewStateMask,
        instance_states: DDS::InstanceStateMask,
    ) -> Result<Vec<Sample<T>>, BatchReadError<T>> {
        match take_raw_loan(
            &self.reader,
            instance_handle,
            None::<&DDS::ReadCondition>,
            sample_states,
            view_states,
            instance_states,
            max_samples,
            false,
            false,
        ) {
            Ok(loan) => Self::decode_batch(loan),
            Err(rc) if rc == DDS::RETCODE_NO_DATA => Ok(Vec::new()),
            Err(rc) => Err(BatchReadError::Dds(rc)),
        }
    }

    pub fn read_instance(
        &self,
        instance_handle: DDS::InstanceHandle_t,
        max_samples: i32,
        sample_states: DDS::SampleStateMask,
        view_states: DDS::ViewStateMask,
        instance_states: DDS::InstanceStateMask,
    ) -> Result<Vec<Sample<T>>, BatchReadError<T>> {
        match take_raw_loan(
            &self.reader,
            instance_handle,
            None::<&DDS::ReadCondition>,
            sample_states,
            view_states,
            instance_states,
            max_samples,
            false,
            true,
        ) {
            Ok(loan) => Self::decode_batch(loan),
            Err(rc) if rc == DDS::RETCODE_NO_DATA => Ok(Vec::new()),
            Err(rc) => Err(BatchReadError::Dds(rc)),
        }
    }

    pub fn take_w_condition(
        &self,
        condition: &impl DDS::ReadConditionHandle,
        max_samples: i32,
    ) -> Result<Vec<Sample<T>>, BatchReadError<T>> {
        match take_raw_loan(
            &self.reader,
            DDS::HANDLE_NIL,
            Some(condition),
            DDS::ANY_SAMPLE_STATE,
            DDS::ANY_VIEW_STATE,
            DDS::ANY_INSTANCE_STATE,
            max_samples,
            false,
            false,
        ) {
            Ok(loan) => Self::decode_batch(loan),
            Err(rc) if rc == DDS::RETCODE_NO_DATA => Ok(Vec::new()),
            Err(rc) => Err(BatchReadError::Dds(rc)),
        }
    }

    pub fn read_w_condition(
        &self,
        condition: &impl DDS::ReadConditionHandle,
        max_samples: i32,
    ) -> Result<Vec<Sample<T>>, BatchReadError<T>> {
        match take_raw_loan(
            &self.reader,
            DDS::HANDLE_NIL,
            Some(condition),
            DDS::ANY_SAMPLE_STATE,
            DDS::ANY_VIEW_STATE,
            DDS::ANY_INSTANCE_STATE,
            max_samples,
            false,
            true,
        ) {
            Ok(loan) => Self::decode_batch(loan),
            Err(rc) if rc == DDS::RETCODE_NO_DATA => Ok(Vec::new()),
            Err(rc) => Err(BatchReadError::Dds(rc)),
        }
    }

    pub fn take_next_instance_w_condition(
        &self,
        condition: &impl DDS::ReadConditionHandle,
        prev_handle: DDS::InstanceHandle_t,
        max_samples: i32,
    ) -> Result<Vec<Sample<T>>, BatchReadError<T>> {
        match take_raw_loan(
            &self.reader,
            prev_handle,
            Some(condition),
            DDS::ANY_SAMPLE_STATE,
            DDS::ANY_VIEW_STATE,
            DDS::ANY_INSTANCE_STATE,
            max_samples,
            true,
            false,
        ) {
            Ok(loan) => Self::decode_batch(loan),
            Err(rc) if rc == DDS::RETCODE_NO_DATA => Ok(Vec::new()),
            Err(rc) => Err(BatchReadError::Dds(rc)),
        }
    }

    pub fn read_next_instance_w_condition(
        &self,
        condition: &impl DDS::ReadConditionHandle,
        prev_handle: DDS::InstanceHandle_t,
        max_samples: i32,
    ) -> Result<Vec<Sample<T>>, BatchReadError<T>> {
        match take_raw_loan(
            &self.reader,
            prev_handle,
            Some(condition),
            DDS::ANY_SAMPLE_STATE,
            DDS::ANY_VIEW_STATE,
            DDS::ANY_INSTANCE_STATE,
            max_samples,
            true,
            true,
        ) {
            Ok(loan) => Self::decode_batch(loan),
            Err(rc) if rc == DDS::RETCODE_NO_DATA => Ok(Vec::new()),
            Err(rc) => Err(BatchReadError::Dds(rc)),
        }
    }

    pub fn get_key_value(
        &self,
        key_holder: &mut T,
        handle: DDS::InstanceHandle_t,
    ) -> DDS::ReturnCode_t {
        let (payload, key_only) = match get_key_value_reader_raw(&self.reader, handle) {
            Ok(v) => v,
            Err(rc) => return rc,
        };
        let Ok(mut r) = CdrReader::from_bytes(&payload) else {
            return DDS::RETCODE_ERROR;
        };
        let decoded = if key_only {
            T::deserialize_key(&mut r)
        } else {
            T::deserialize_keys_from_sample(&mut r)
        };
        match decoded {
            Ok(val) => {
                key_holder.copy_key_fields_from(&val);
                DDS::RETCODE_OK
            }
            Err(_) => DDS::RETCODE_ERROR,
        }
    }

    pub fn lookup_instance(&self, key: &T) -> DDS::InstanceHandle_t {
        let kh = if T::HAS_KEY {
            match key.compute_key_hash() {
                Ok(h) => Some(h),
                Err(_) => return DDS::HANDLE_NIL,
            }
        } else {
            None
        };
        lookup_instance_reader_raw(&self.reader, kh)
    }
}

// ── WaitSet leased attachment helpers ────────────────────────────────────────

unsafe extern "C" fn release_leased_condition(ctx: *mut c_void) {
    if !ctx.is_null() {
        let _ = Box::from_raw(ctx as *mut DDS::Condition);
    }
}

/// Attach `condition` to `waitset` using `zzdds`'s leased-attachment contract
/// so the returned condition handles stay valid across concurrent detach/destroy.
pub fn waitset_attach_condition(
    waitset: &DDS::WaitSet,
    condition: &impl DDS::ConditionHandle,
) -> DDS::ReturnCode_t {
    let raw_ws = waitset.raw_handle();
    if raw_ws.is_null() {
        return DDS::RETCODE_ALREADY_DELETED;
    }
    let raw_c = condition.as_DDS_Condition_raw();
    if raw_c.is_null() {
        return DDS::RETCODE_ALREADY_DELETED;
    }
    let Some(boxed_cond) = (unsafe { DDS::Condition::from_raw_handle(raw_c) }) else {
        return DDS::RETCODE_ALREADY_DELETED;
    };
    let ctx = Box::into_raw(Box::new(boxed_cond)) as *mut c_void;
    let mut accepted = false;
    let rc = unsafe {
        zzdds_waitset_attach_condition_with_release(
            raw_ws,
            raw_c,
            ctx,
            Some(release_leased_condition),
            &mut accepted,
        )
    };
    if !accepted {
        unsafe { release_leased_condition(ctx); }
    }
    rc
}

fn collect_waitset_result(res: *mut ZzddsWaitSetResult) -> Vec<DDS::Condition> {
    if res.is_null() {
        return Vec::new();
    }
    let len = unsafe { zzdds_waitset_result_length(res) };
    let mut out = Vec::with_capacity(len as usize);
    for i in 0..len {
        let ctx = unsafe { zzdds_waitset_result_release_ctx(res, i) };
        if !ctx.is_null() {
            let cond = unsafe { (&*(ctx as *const DDS::Condition)).clone() };
            out.push(cond);
        } else {
            let raw = unsafe { zzdds_waitset_result_condition(res, i) };
            if let Some(cond) = unsafe { DDS::Condition::from_raw_handle(raw) } {
                out.push(cond);
            }
        }
    }
    unsafe { zzdds_waitset_result_free(res); }
    out
}

/// Wait on `waitset` using `zzdds_waitset_wait_leased`.
pub fn waitset_wait(
    waitset: &DDS::WaitSet,
    timeout: DDS::Duration_t,
) -> Result<Vec<DDS::Condition>, DDS::ReturnCode_t> {
    let raw_ws = waitset.raw_handle();
    if raw_ws.is_null() {
        return Err(DDS::RETCODE_ALREADY_DELETED);
    }
    let c_timeout = dcps_ffi::C_DDS_Duration_t {
        sec: timeout.sec,
        nanosec: timeout.nanosec,
    };
    let mut res: *mut ZzddsWaitSetResult = ::core::ptr::null_mut();
    let rc = unsafe { zzdds_waitset_wait_leased(raw_ws, &c_timeout, &mut res) };
    if rc != DDS::RETCODE_OK {
        return Err(rc);
    }
    Ok(collect_waitset_result(res))
}

/// Query attached conditions on `waitset` using `zzdds_waitset_get_conditions_leased`.
pub fn waitset_get_conditions(
    waitset: &DDS::WaitSet,
) -> Result<Vec<DDS::Condition>, DDS::ReturnCode_t> {
    let raw_ws = waitset.raw_handle();
    if raw_ws.is_null() {
        return Err(DDS::RETCODE_ALREADY_DELETED);
    }
    let mut res: *mut ZzddsWaitSetResult = ::core::ptr::null_mut();
    let rc = unsafe { zzdds_waitset_get_conditions_leased(raw_ws, &mut res) };
    if rc != DDS::RETCODE_OK {
        return Err(rc);
    }
    Ok(collect_waitset_result(res))
}

// ── ContentFilteredTopic fallback sample matching ────────────────────────────

struct CftMatchCtx<'a, F> {
    get_field: &'a F,
    kept_strings: Vec<String>,
}

unsafe extern "C" fn cft_field_get_trampoline<F>(
    raw: *mut c_void,
    field: *const c_char,
    field_len: usize,
    out: *mut ZzddsFilterValue,
) -> bool
where
    F: Fn(&str) -> Option<FilterFieldValue>,
{
    if raw.is_null() || field.is_null() || out.is_null() {
        return false;
    }
    let res = ::std::panic::catch_unwind(::std::panic::AssertUnwindSafe(|| {
        let ctx = &mut *(raw as *mut CftMatchCtx<'_, F>);
        let bytes = ::core::slice::from_raw_parts(field as *const u8, field_len);
        let Ok(fname) = ::core::str::from_utf8(bytes) else {
            return false;
        };
        let Some(val) = (ctx.get_field)(fname) else {
            return false;
        };
        match val {
            FilterFieldValue::String(s) => {
                ctx.kept_strings.push(s);
                let stored = ctx.kept_strings.last().unwrap().as_bytes();
                *out = ZzddsFilterValue {
                    kind: 0,
                    s_ptr: if stored.is_empty() { ::core::ptr::null() } else { stored.as_ptr() },
                    s_len: stored.len(),
                    ..ZzddsFilterValue::ZERO
                };
                true
            }
            FilterFieldValue::Bool(b) => {
                *out = ZzddsFilterValue { kind: 1, i: if b { 1 } else { 0 }, ..ZzddsFilterValue::ZERO };
                true
            }
            FilterFieldValue::Int(i) => {
                *out = ZzddsFilterValue { kind: 1, i, ..ZzddsFilterValue::ZERO };
                true
            }
            FilterFieldValue::Uint(u) => {
                *out = ZzddsFilterValue { kind: 2, u, ..ZzddsFilterValue::ZERO };
                true
            }
            FilterFieldValue::Float32(f) => {
                *out = ZzddsFilterValue { kind: 3, f: f as f64, ..ZzddsFilterValue::ZERO };
                true
            }
            FilterFieldValue::Float(f) => {
                *out = ZzddsFilterValue { kind: 4, f, ..ZzddsFilterValue::ZERO };
                true
            }
            FilterFieldValue::Float128(v) => {
                *out = ZzddsFilterValue { kind: 5, f128_bytes: v.0, ..ZzddsFilterValue::ZERO };
                true
            }
        }
    }));
    res.unwrap_or(false)
}

/// Evaluate `cft`'s SQL filter expression against an in-memory sample via `get_field`.
pub fn cft_match_sample<F>(
    cft: &impl DDS::ContentFilteredTopicHandle,
    get_field: F,
) -> bool
where
    F: Fn(&str) -> Option<FilterFieldValue>,
{
    let raw_cft = cft.as_DDS_ContentFilteredTopic_raw();
    let mut ctx = CftMatchCtx {
        get_field: &get_field,
        kept_strings: Vec::new(),
    };
    unsafe {
        zzdds_cft_match_sample(
            raw_cft,
            &mut ctx as *mut CftMatchCtx<'_, F> as *mut c_void,
            cft_field_get_trampoline::<F>,
        )
    }
}

// ── Process configuration & custom allocator bootstrap ───────────────────────

/// Install a process-wide TOML configuration file before creating any factory.
pub fn configure_from_file(path: &str) -> DDS::ReturnCode_t {
    let Ok(c_path) = CString::new(path) else {
        return DDS::RETCODE_BAD_PARAMETER;
    };
    unsafe { zzdds_process_configure_from_file(c_path.as_ptr(), ::core::ptr::null()) }
}

/// Install a process-wide TOML configuration file using a caller-owned `ZidlAllocator`.
///
/// # Safety
/// `allocator` and its `ctx` must remain valid for the entire lifetime of the process.
pub unsafe fn configure_from_file_with_allocator(
    path: &str,
    allocator: *const ZidlAllocator,
) -> DDS::ReturnCode_t {
    let Ok(c_path) = CString::new(path) else {
        return DDS::RETCODE_BAD_PARAMETER;
    };
    zzdds_process_configure_from_file(c_path.as_ptr(), allocator)
}

/// Create a `zzdds::ext::DomainParticipantFactory` backed by a caller-owned `ZidlAllocator`.
///
/// # Safety
/// `allocator` and its `ctx` must outlive the created factory and every entity created from it.
pub unsafe fn create_factory_with_allocator(
    allocator: *const ZidlAllocator,
) -> Option<ext::DomainParticipantFactory> {
    let raw = zzdds_DomainParticipantFactory_create_with_allocator(allocator);
    ext::DomainParticipantFactory::from_raw_handle(raw)
}

// ── Extension narrowing helpers (DDS::* -> zzdds::ext::*) ───────────────────

pub fn as_zzdds_factory(
    factory: &impl DDS::DomainParticipantFactoryHandle,
) -> Option<ext::DomainParticipantFactory> {
    let raw = factory.as_DDS_DomainParticipantFactory_raw();
    if raw.is_null() {
        return None;
    }
    let ext_raw = unsafe { DDS_DomainParticipantFactory_as_zzdds_DomainParticipantFactory(raw) };
    unsafe { ext::DomainParticipantFactory::from_raw_handle(ext_raw) }
}

pub fn as_zzdds_participant(
    participant: &impl DDS::DomainParticipantHandle,
) -> Option<ext::DomainParticipant> {
    let raw = participant.as_DDS_DomainParticipant_raw();
    if raw.is_null() {
        return None;
    }
    let ext_raw = unsafe { DDS_DomainParticipant_as_zzdds_DomainParticipant(raw) };
    unsafe { ext::DomainParticipant::from_raw_handle(ext_raw) }
}

pub fn as_zzdds_topic(topic: &impl DDS::TopicHandle) -> Option<ext::Topic> {
    let raw = topic.as_DDS_Topic_raw();
    if raw.is_null() {
        return None;
    }
    let ext_raw = unsafe { DDS_Topic_as_zzdds_Topic(raw) };
    unsafe { ext::Topic::from_raw_handle(ext_raw) }
}

pub fn as_zzdds_publisher(publisher: &impl DDS::PublisherHandle) -> Option<ext::Publisher> {
    let raw = publisher.as_DDS_Publisher_raw();
    if raw.is_null() {
        return None;
    }
    let ext_raw = unsafe { DDS_Publisher_as_zzdds_Publisher(raw) };
    unsafe { ext::Publisher::from_raw_handle(ext_raw) }
}

pub fn as_zzdds_subscriber(subscriber: &impl DDS::SubscriberHandle) -> Option<ext::Subscriber> {
    let raw = subscriber.as_DDS_Subscriber_raw();
    if raw.is_null() {
        return None;
    }
    let ext_raw = unsafe { DDS_Subscriber_as_zzdds_Subscriber(raw) };
    unsafe { ext::Subscriber::from_raw_handle(ext_raw) }
}

pub fn as_zzdds_data_writer(writer: &impl DDS::DataWriterHandle) -> Option<ext::DataWriter> {
    let raw = writer.as_DDS_DataWriter_raw();
    if raw.is_null() {
        return None;
    }
    let ext_raw = unsafe { DDS_DataWriter_as_zzdds_DataWriter(raw) };
    unsafe { ext::DataWriter::from_raw_handle(ext_raw) }
}

pub fn as_zzdds_data_reader(reader: &impl DDS::DataReaderHandle) -> Option<ext::DataReader> {
    let raw = reader.as_DDS_DataReader_raw();
    if raw.is_null() {
        return None;
    }
    let ext_raw = unsafe { DDS_DataReader_as_zzdds_DataReader(raw) };
    unsafe { ext::DataReader::from_raw_handle(ext_raw) }
}

pub fn as_zzdds_content_filtered_topic(
    cft: &impl DDS::ContentFilteredTopicHandle,
) -> Option<ext::ContentFilteredTopic> {
    let raw = cft.as_DDS_ContentFilteredTopic_raw();
    if raw.is_null() {
        return None;
    }
    let ext_raw = unsafe { DDS_ContentFilteredTopic_as_zzdds_ContentFilteredTopic(raw) };
    unsafe { ext::ContentFilteredTopic::from_raw_handle(ext_raw) }
}

pub fn topic_as_description(topic: &impl DDS::TopicHandle) -> Option<DDS::TopicDescription> {
    let raw = topic.as_DDS_Topic_raw();
    if raw.is_null() {
        return None;
    }
    let desc_raw = unsafe { zzdds_topic_as_description(raw) };
    unsafe { DDS::TopicDescription::from_raw_handle(desc_raw) }
}
