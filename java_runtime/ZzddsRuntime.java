package io.zzdds.runtime;

/**
 * Hand-written native runtime backing the zzdds plugin's
 * Java output (`<Topic>TypeSupport`/`<Topic>DataWriter`/`<Topic>DataReader`).
 *
 * Unlike C/C++, Java's CDR is inlined into each generated type (no companion
 * runtime library — see zzdds/docs/language-bindings.md), so the generated
 * wrapper classes only need a small, fixed, non-generated native surface to
 * cross into zzdds: register a type, write raw bytes, take/read raw bytes.
 * Factories come from the generated
 * {@code Zzdds.zzdds.DomainParticipantFactory.create()} or
 * {@code Dcps.DDS.DomainParticipantFactory.get_instance()}.
 *
 * Implemented by java_runtime/zzdds_java_runtime.c, built into
 * libzzdds_jni.so alongside the zidl-generated entity JNI bridge
 * (dcps_jni.c) — see zzdds/build.zig's `-Djava-binding=true` section.
 */
public final class ZzddsRuntime {
    private ZzddsRuntime() {}

    static { System.loadLibrary("zzdds_jni"); }

    /**
     * Registers `typeClass`'s TypeSupport with zzdds under `typeName`, before
     * any topic of the type exists. `typeClass` (the plugin's generated
     * `<Type>TypeSupport`) must declare:
     *
     * - `static byte[] processSampleFromCdr(byte[] payload, boolean keyOnly)`,
     *   which decodes a received sample, or with `keyOnly` a DISPOSE/UNREGISTER
     *   sample's key-only payload, and returns its 16-byte key hash. Throwing
     *   rejects the sample: the reader discards it and counts it lost
     *   (SAMPLE_LOST).
     * - `static final boolean HAS_KEY`, whether the type has `@key` members.
     *
     * Registrations are immutable: a second registration of the type on the
     * same participant fails. `typeClass` may additionally declare:
     *
     * - `static Object getFieldFromCdr(byte[] payload, String field)` method
     *   (zidl generates this on every topic struct too) — when present, a
     *   `DataReader` created against a `ContentFilteredTopic` for this type
     *   filters automatically, at the reader layer, with no app-side
     *   re-checking. Returns `null` for an unknown field, a boxed
     *   `Long`/`Double` for an int-like/float-like field, or a `String` for a
     *   string-like one. Optional: a `typeClass` without one still registers
     *   fine, it just gets no automatic CFT filtering (every sample passes
     *   through unfiltered, the same as any other binding's TypeSupport with
     *   a NULL get_field callback).
     *
     * - {@code static Object[] getFieldsFromCdr(byte[] payload, String[] fields)}
     *   may accompany {@code getFieldFromCdr}. Return one result per distinct
     *   name in the same order, with null for unavailable fields. An exception,
     *   null array or length mismatch retries individual lookups.
     *
     * Backed by `zzdds_register_type_support_checked_ctx_batch` (see
     * `zzdds_c.h`), which forwards a per-registration native context to the
     * callbacks — unbounded (no fixed slot count) and reclaimed automatically
     * when `participant` is destroyed.
     */
    public static native int registerTypeSupport(Object participant, String typeName, Class<?> typeClass);

    /** Copies a type's XTypes TypeInformation and TypeObjects, as zidl
     * generates them, into {@code participant}, which announces and serves
     * them (`zzdds_register_type_metadata`). Returns a DDS ReturnCode_t. */
    public static native int registerTypeMetadata(Object participant, String typeName, byte[] typeInformation, byte[] typeObjects);

    /** Which of a type's getters answers a filter first: the generated one,
     * or the type's registered TypeObjects. AUTO is the binding's choice:
     * for types registered from Java, the TypeObjects. */
    public static final int FIELD_ACCESS_AUTO = 0;
    public static final int FIELD_ACCESS_GENERATED = 1;
    public static final int FIELD_ACCESS_DYNAMIC = 2;

    /** Sets the registered type's field access, one of {@code FIELD_ACCESS_*},
     * for readers created afterwards (`zzdds_set_type_field_access`): a DDS
     * ReturnCode_t, PRECONDITION_NOT_MET once a topic of the type exists. */
    public static native int setTypeFieldAccess(Object participant, String typeName, int access);

    /** A ContentFilteredTopic's filter over serialized samples, through the
     * field getter a reader of it created now would get (`zzdds_cdr_filter`):
     * a handle, or 0. It counts as a reader of {@code cft} until
     * {@link #cdrFilterDelete}, which comes before the participant's deletion. */
    public static native long cdrFilterCreate(Object cft);

    /** Whether the filter's reader would deliver the sample in the direct
     * buffer {@code payload}'s first {@code length} bytes, with its
     * encapsulation header, read where it is. */
    public static native boolean cdrFilterMatch(long filter, java.nio.ByteBuffer payload, int length);

    /** Deletes the filter. As in C, the handle is raw: delete it once every
     * match on it has returned, and use it no more. */
    public static native void cdrFilterDelete(long filter);

    /** The raw path to `register_instance`: the handle of `keyHash`'s
     * instance on `writer`, registering it if it is not, or 0 (HANDLE_NIL).
     * `keyCdr`, the instance's key-only CDR with its encapsulation header, is
     * its key for `get_key_value` if it has none yet; null if there is none. */
    public static native long registerInstanceRaw(Object writer, byte[] keyHash, byte[] keyCdr);

    /** The raw path to the writer-side `get_key_value`: returns a DDS return
     * code and, on OK, puts the key `handle`'s instance keeps in
     * `payloadOut[0]` and, if `keyOnlyOut` is not null, whether it is
     * key-only CDR (else a complete sample) in `keyOnlyOut[0]`. BAD_PARAMETER
     * for a handle whose instance has no key, NOT_ENABLED until the writer is
     * enabled, ALREADY_DELETED once it is deleted. */
    public static native int getKeyValueWriter(Object writer, long handle, byte[][] payloadOut, boolean[] keyOnlyOut);

    /** Looks up the instance handle for `keyHash` -- the raw path to the
     * writer-side `lookup_instance`. Returns `DDS_HANDLE_NIL` (0) if that
     * key's instance was never registered or written. */
    public static native long lookupInstanceWriterRaw(Object writer, byte[] keyHash);

    /** As getKeyValueWriter, for the reader-side `get_key_value`. */
    public static native int getKeyValueReader(Object reader, long handle, byte[][] payloadOut, boolean[] keyOnlyOut);

    /** Looks up the instance handle for `keyHash` -- the raw path to the
     * reader-side `lookup_instance`. Returns `DDS_HANDLE_NIL` (0) if no
     * alive sample has arrived for that key. */
    public static native long lookupInstanceReaderRaw(Object reader, byte[] keyHash);

    /** Resolves a named field (e.g. "color", "x") on whatever sample the
     * caller currently has in hand, for {@link #cftMatchSample}. Return a
     * {@code String}, {@code Long}, {@code java.math.BigInteger} (unsigned
     * 64-bit or signed 64-bit), {@code Float}, {@code Double}, or
     * {@code io.zidl.cdr.Float128}; return {@code null} for an unknown field
     * (matches zzdds's own FieldAccessor.get returning null). Other boxed
     * types (such as {@code Integer}) are not recognized and are treated like
     * unknown fields. */
    public interface FieldAccessor {
        Object get(String field);
    }

    /**
     * Evaluates {@code cft}'s filter expression against one sample via
     * {@code accessor}, using zzdds's own filter parser/evaluator.
     *
     * If the type's {@code getFieldFromCdr} static method is present (see
     * {@link #registerTypeSupport}), a {@code DataReader} created against a
     * {@code ContentFilteredTopic} already filters automatically at the
     * reader layer -- you don't need this. Use {@code cftMatchSample} when
     * a type has no {@code getFieldFromCdr} (e.g. a hand-written
     * TypeSupport class predating that contract), or to test an
     * already-deserialized sample against a filter outside the context of a
     * live {@code DataReader} (e.g. tooling/tests) -- mirrors {@code
     * zzdds_c.h}'s {@code zzdds_cft_match_sample}, the same fallback/
     * lower-level role for C/C++.
     *
     * Returns true if the sample passes the filter (should be delivered) --
     * also true for a null {@code cft} (no filter active).
     */
    public static native boolean cftMatchSample(Object cft, FieldAccessor accessor);

    /**
     * Narrows a plain {@code io.zzdds.dcps.Dcps.DDS.DataWriter} (as returned
     * by {@code Publisher.create_datawriter}) to zzdds's own
     * {@code io.zzdds.ext.Zzdds.zzdds.DataWriter} extension view — e.g. to
     * reach {@code set_listener_ex}/{@code on_reliable_reader_ready}. Same
     * underlying native entity, just a different generated interface view
     * (see {@code include/zzdds_c.h}'s {@code DDS_DataWriter_as_zzdds_DataWriter}).
     * Only valid for writers created through a zzdds
     * {@code DomainParticipantFactory} (true for every writer this binding
     * can produce). Returns an {@code io.zzdds.ext.DataWriterImpl}.
     */
    public static native Object asZzddsDataWriter(Object writer);

    /**
     * Narrows a plain {@code io.zzdds.dcps.Dcps.DDS.Publisher} (as returned
     * by {@code DomainParticipant.create_publisher}) to zzdds's own
     * {@code io.zzdds.ext.Zzdds.zzdds.Publisher} extension view, to reach
     * {@code create_datawriter_ex}: create a writer with a
     * {@code DataWriterListenerEx} installed from the start, so no
     * {@code on_publication_matched} or {@code on_reliable_reader_ready}
     * during creation is missed. See {@code include/zzdds_c.h}'s
     * {@code DDS_Publisher_as_zzdds_Publisher}. Returns an
     * {@code io.zzdds.ext.PublisherImpl}.
     */
    public static native Object asZzddsPublisher(Object publisher);

    /**
     * Same as {@link #asZzddsPublisher} for a {@code DomainParticipant}, to
     * reach {@code get_discovery_status} and {@code wait_discovery_ready}.
     * Returns an {@code io.zzdds.ext.DomainParticipantImpl}.
     */
    public static native Object asZzddsParticipant(Object participant);

    /**
     * Same as {@link #asZzddsPublisher} for a {@code Subscriber}, to reach
     * {@code create_datareader_ex}. Returns an
     * {@code io.zzdds.ext.SubscriberImpl}.
     */
    public static native Object asZzddsSubscriber(Object subscriber);

    /**
     * Narrows a plain {@code io.zzdds.dcps.Dcps.DDS.ContentFilteredTopic} (as
     * returned by {@code DomainParticipant.create_contentfilteredtopic}) to
     * zzdds's own {@code io.zzdds.ext.Zzdds.zzdds.ContentFilteredTopic}
     * extension view, to reach {@code set_filter_expression}: change the
     * filter expression in place, keeping readers on the topic matched. See
     * {@code include/zzdds_c.h}'s
     * {@code DDS_ContentFilteredTopic_as_zzdds_ContentFilteredTopic}. Returns
     * an {@code io.zzdds.ext.ContentFilteredTopicImpl}.
     */
    public static native Object asZzddsContentFilteredTopic(Object cft);

    /**
     * Resolves {@code path} as a zzdds TOML config file and installs it as
     * the process-wide default participant config, entirely native-side —
     * the real API this binding previously lacked (see {@code shape}'s own
     * README history / {@code docs/design/shape-reference-app.md}'s MVP note
     * for the {@code ./zzdds.toml}-staging workaround this replaces). Must be
     * called before the first factory is created in this process. Mirrors
     * {@code zzdds_c.h}'s {@code zzdds_process_configure_from_file} — the
     * same function C/C++ call directly, just JNI-wrapped. Returns the
     * {@code DDS_ReturnCode_t} value as an {@code int}.
     */
    public static native int configureFromFile(String path);

    /**
     * Narrows a plain {@code io.zzdds.dcps.Dcps.DDS.DomainParticipantFactory},
     * such as the one {@code get_instance()} returns, to zzdds's own
     * {@code io.zzdds.ext.Zzdds.zzdds.DomainParticipantFactory} extension view
     * — e.g. to reach {@code create_participant_ex}/
     * {@code set_default_participant_config}/{@code get_default_participant_config}.
     * Same underlying native factory, just a different generated interface
     * view (see {@code include/zzdds_c.h}'s
     * {@code DDS_DomainParticipantFactory_as_zzdds_DomainParticipantFactory}).
     * Returns an {@code io.zzdds.ext.DomainParticipantFactoryImpl};
     * a factory that already is one (from
     * {@code Zzdds.zzdds.DomainParticipantFactory.create()}) is returned as is.
     */
    public static native Object asZzddsFactory(Object factory);
}
