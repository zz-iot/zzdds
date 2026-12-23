//! Exercise nil handles through the same DDS interfaces as live entities.
const testing = @import("std").testing;
const DDS = @import("zzdds_generated").DDS;
const dcps = @import("zzdds").dcps;

test "nil entities stay nil through factory lookup, child creation and base views" {
    const factory = dcps.nil_factory;
    const participant = factory.create_participant(0, .{}, null, 0);
    try testing.expectEqual(dcps.NIL_PTR, participant.ptr);
    try testing.expectEqual(dcps.NIL_PTR, factory.lookup_participant(0).ptr);
    try testing.expectEqual(DDS.RETCODE_ERROR, factory.delete_participant(participant));

    const pub_ = participant.create_publisher(.{}, null, 0);
    const sub = participant.create_subscriber(.{}, null, 0);
    const topic = participant.create_topic("T", "Sample", .{}, null, 0);
    const writer = pub_.create_datawriter(topic, .{}, null, 0);
    const reader = sub.create_datareader(topic.as_TopicDescription(), .{}, null, 0);
    inline for (.{ participant, pub_, sub, topic, writer, reader }) |child| {
        try testing.expectEqual(dcps.NIL_PTR, child.ptr);
        try testing.expectEqual(DDS.RETCODE_ERROR, child.enable());
        const entity = child.as_Entity();
        try testing.expectEqual(dcps.NIL_PTR, entity.ptr);
        try testing.expectEqual(DDS.RETCODE_ERROR, entity.enable());
        try testing.expectEqual(DDS.HANDLE_NIL, entity.get_instance_handle());
        try testing.expectEqual(0, entity.get_status_changes());
        try testing.expectEqual(dcps.NIL_PTR, entity.get_statuscondition().ptr);
    }
    try testing.expectEqual(DDS.RETCODE_ERROR, pub_.delete_datawriter(writer));
    try testing.expectEqual(DDS.RETCODE_ERROR, sub.delete_datareader(reader));
    try testing.expectEqual(DDS.RETCODE_ERROR, participant.delete_topic(topic));
    try testing.expectEqual(DDS.RETCODE_ERROR, participant.delete_contained_entities());
}

test "nil participant reports unsupported discovery queries and leaves handles intact" {
    const participant = dcps.nil_participant;
    var storage = [_]DDS.InstanceHandle_t{42};
    const original = DDS.InstanceHandleSeq{ ._buffer = &storage, ._maximum = 1, ._length = 1 };
    var handles = original;
    try testing.expectEqual(DDS.RETCODE_UNSUPPORTED, participant.get_discovered_participants(&handles));
    try testing.expectEqualDeep(original, handles);
    try testing.expectEqual(DDS.RETCODE_UNSUPPORTED, participant.get_discovered_topics(&handles));
    try testing.expectEqualDeep(original, handles);
    try testing.expectEqual(42, storage[0]);

    var peer = DDS.ParticipantBuiltinTopicData{};
    var topic = DDS.TopicBuiltinTopicData{};
    try testing.expectEqual(DDS.RETCODE_UNSUPPORTED, participant.get_discovered_participant_data(&peer, 42));
    try testing.expectEqual(DDS.RETCODE_UNSUPPORTED, participant.get_discovered_topic_data(&topic, 42));
    try testing.expect(!participant.contains_entity(42));
}

test "nil reader and writer leave matched status outputs intact" {
    const publication = DDS.PublicationMatchedStatus{ .current_count = 3, .total_count = 7 };
    const subscription = DDS.SubscriptionMatchedStatus{ .current_count = 2, .total_count = 5 };
    var pub_status = publication;
    var sub_status = subscription;
    try testing.expectEqual(DDS.RETCODE_ERROR, dcps.nil_datawriter.get_publication_matched_status(&pub_status));
    try testing.expectEqualDeep(publication, pub_status);
    try testing.expectEqual(DDS.RETCODE_ERROR, dcps.nil_datareader.get_subscription_matched_status(&sub_status));
    try testing.expectEqualDeep(subscription, sub_status);
}

test "nil writer rejects writes and loans without taking the caller's buffer" {
    const writer = dcps.nil_datawriter;
    var bytes = [_]u8{ 1, 2, 3, 4 };
    const original = DDS.OctetSeq{ ._buffer = &bytes, ._length = 3, ._maximum = bytes.len };
    var payload = original;
    try testing.expectEqual(DDS.RETCODE_ERROR, writer.write_raw(null, DDS.HANDLE_NIL, &payload, .ALIVE_WRITE_KIND, .{}));
    try testing.expectEqual(DDS.RETCODE_ERROR, writer.loan_raw(8, &payload));
    try testing.expectEqualDeep(original, payload);
    try testing.expectEqual(DDS.RETCODE_ERROR, writer.publish_loan_raw(&payload, null, DDS.HANDLE_NIL, .ALIVE_WRITE_KIND, .{}));
    try testing.expectEqualDeep(original, payload);
    try testing.expectEqual(DDS.RETCODE_ERROR, writer.return_loan_raw(&payload));
    try testing.expectEqualDeep(original, payload);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, &bytes);
}

test "nil reader leaves raw read and take sequences and their storage intact" {
    const reader = dcps.nil_datareader;
    var bytes = [_]u8{ 1, 2, 3 };
    var samples = [_]DDS.OctetSeq{.{ ._buffer = &bytes, ._maximum = bytes.len, ._length = bytes.len }};
    var keys: [16]u8 = @splat(0xab);
    var infos = [_]DDS.SampleInfo{.{ .instance_handle = 42, .valid_data = true }};
    const original_samples = samples;
    const original_keys = keys;
    const original_infos = infos;
    const payloads = DDS.OctetSeqSeq{ ._buffer = &samples, ._maximum = 1, ._length = 1 };
    const hashes = DDS.OctetSeq{ ._buffer = &keys, ._maximum = keys.len, ._length = keys.len };
    const metadata = DDS.SampleInfoSeq{ ._buffer = &infos, ._maximum = 1, ._length = 1 };
    const vt = reader.vtable;
    for ([_]@TypeOf(vt.read_raw){ vt.read_raw, vt.take_raw, vt.read_next_instance_raw, vt.take_next_instance_raw }) |op| {
        var data = payloads;
        var key_hashes = hashes;
        var sample_infos = metadata;
        const rc = op(
            reader.ptr,
            &data,
            &key_hashes,
            &sample_infos,
            DDS.HANDLE_NIL,
            dcps.nil_readcondition,
            DDS.ANY_SAMPLE_STATE,
            DDS.ANY_VIEW_STATE,
            DDS.ANY_INSTANCE_STATE,
            1,
        );
        try testing.expectEqual(DDS.RETCODE_ERROR, rc);
        try testing.expectEqualDeep(payloads, data);
        try testing.expectEqualDeep(hashes, key_hashes);
        try testing.expectEqualDeep(metadata, sample_infos);
        try testing.expectEqualDeep(original_samples, samples);
        try testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, &bytes);
        try testing.expectEqualDeep(original_keys, keys);
        try testing.expectEqualDeep(original_infos, infos);
    }
}

test "nil conditions cannot trigger or acquire state" {
    const status = dcps.nil_participant.get_statuscondition();
    try testing.expectEqual(DDS.RETCODE_ERROR, status.set_enabled_statuses(DDS.DATA_AVAILABLE_STATUS));
    try testing.expectEqual(0, status.get_enabled_statuses());
    try testing.expectEqual(dcps.NIL_PTR, status.get_entity().ptr);
    const guard = dcps.nil_guardcondition;
    try testing.expectEqual(DDS.RETCODE_ERROR, guard.set_trigger_value(true));
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, guard.destroy());

    const reader = dcps.nil_datareader;
    const read = reader.create_readcondition(DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE);
    const query = reader.create_querycondition(DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE, "x > 0", null);
    try testing.expectEqualStrings("", query.get_query_expression());
    try testing.expectEqual(DDS.RETCODE_ERROR, query.set_query_parameters(&.{}));
    inline for (.{ read, query, query.as_ReadCondition() }) |rc| {
        try testing.expectEqual(dcps.NIL_PTR, rc.ptr);
        try testing.expectEqual(0, rc.get_sample_state_mask());
        try testing.expectEqual(0, rc.get_view_state_mask());
        try testing.expectEqual(0, rc.get_instance_state_mask());
        try testing.expectEqual(dcps.NIL_PTR, rc.get_datareader().ptr);
    }
    inline for (.{ status, guard, read, query }) |condition| {
        try testing.expect(!condition.get_trigger_value());
    }
    for ([_]DDS.Condition{ status.as_Condition(), guard.as_Condition(), read.as_Condition(), query.as_ReadCondition().as_Condition() }) |base| {
        try testing.expectEqual(dcps.NIL_PTR, base.ptr);
        try testing.expect(!base.get_trigger_value());
    }
}

test "nil WaitSet rejects a live condition and preserves the caller's condition list" {
    const guard = try dcps.GuardConditionImpl.init(testing.allocator);
    defer guard.deinit();
    const condition = guard.toCondition();
    const ws = dcps.nil_waitset;
    try testing.expectEqual(DDS.RETCODE_ERROR, ws.attach_condition(condition));
    try testing.expectEqual(DDS.RETCODE_ERROR, ws.detach_condition(condition));

    var storage = [_]DDS.Condition{condition};
    const original = DDS.ConditionSeq{ ._buffer = &storage, ._maximum = 1, ._length = 1 };
    var conditions = original;
    try testing.expectEqual(DDS.RETCODE_ERROR, ws.wait(&conditions, .{}));
    try testing.expectEqualDeep(original, conditions);
    try testing.expectEqual(DDS.RETCODE_ERROR, ws.get_conditions(&conditions));
    try testing.expectEqualDeep(original, conditions);
    try testing.expectEqual(condition.ptr, storage[0].ptr);
    try testing.expectEqual(condition.vtable, storage[0].vtable);
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, ws.shutdown());
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, ws.destroy());
}
