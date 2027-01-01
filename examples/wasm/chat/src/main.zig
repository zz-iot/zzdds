const std = @import("std");
const dds = @import("zzdds");
const wasm = @import("zzdds_wasm");
const chat = @import("chat_types");

pub const std_options: std.Options = .{
    .logFn = wasm.wasm_host.logFn,
};

extern "env" fn js_on_chat_message(
    sender_ptr: [*]const u8,
    sender_len: usize,
    seq: u32,
    text_ptr: [*]const u8,
    text_len: usize,
) void;

const alloc = std.heap.wasm_allocator;
const AllocExports = wasm.wasm_host.exportAllocator(alloc);

export fn wasm_alloc(len: usize) ?[*]u8 {
    return AllocExports.wasmAlloc(len);
}

export fn wasm_free(ptr: ?[*]u8, len: usize) void {
    AllocExports.wasmFree(ptr, len);
}

const TransportType = wasm.WsUdpTransport(wasm.wasm_host.JsNetOps, .{
    .max_handlers = 16,
    .rx_ring_slots = 64,
    .rx_slot_bytes = 4096,
    .max_tx_datagram = 4096,
});
const BackendType = wasm.WasmProgressBackend(TransportType);

const ChatApp = struct {
    ops: wasm.wasm_host.JsNetOps = .{},
    transport: TransportType,
    backend: BackendType,
    rt: dds.runtime.Runtime,
    discovery: *dds.combined_discovery.SpdpSedpDiscovery,
    factory: *dds.dcps.DomainParticipantFactoryImpl,
    writer: chat.zzdds_wasm_chat.ChatMessageDataWriter,
    reader: chat.zzdds_wasm_chat.ChatMessageDataReader,
    sender_name: [64]u8 = @splat(0),
    sender_len: usize = 0,
    next_seq: u32 = 1,
};

var app_ptr: ?*ChatApp = null;

fn ipFromBe(ip_be: u32) [4]u8 {
    var out: [4]u8 = undefined;
    std.mem.writeInt(u32, &out, ip_be, .big);
    return out;
}

export fn chat_init(ip_be: u32, port: u16, name_ptr: [*]const u8, name_len: usize) i32 {
    if (app_ptr != null) return 0;
    initInner(ip_be, port, name_ptr[0..name_len]) catch |err| {
        std.log.err("chat_init failed: {s}", .{@errorName(err)});
        return -1;
    };
    return 0;
}

fn initInner(ip_be: u32, port: u16, name: []const u8) !void {
    wasm.wasm_host.configurePlatform(alloc);

    const app = try alloc.create(ChatApp);
    errdefer alloc.destroy(app);

    app.ops = .{};
    app.transport = TransportType.init(&app.ops, ipFromBe(ip_be), port);
    app.backend = BackendType.init(&app.transport);
    app.backend.bindTransportWake();

    const mono_clock = wasm.wasm_host.monoClock();
    app.rt = dds.runtime.Runtime.init(mono_clock, app.backend.progressBackend(), .{ .mode = .manual });
    errdefer {
        app.rt.releaseOwner();
        app.rt.deinit();
    }

    app.discovery = try dds.combined_discovery.SpdpSedpDiscovery.init(alloc, app.transport.transport(), 0, 5000);
    errdefer app.discovery.deinit();

    var cfg: dds.config.Config = .{};
    cfg.transport.tcp.enabled = false;
    cfg.transport.shmem.enabled = false;
    cfg.transport.udp.ipv6_enabled = false;
    cfg.discovery.multicast_enabled = true;
    cfg.rtps.fragment_size = 1200;
    if (port >= 7410) {
        cfg.transport.udp.participant_id = @as(u32, (port - 7410) / 2);
    }

    app.factory = try dds.dcps.DomainParticipantFactoryImpl.init(
        alloc,
        app.transport.transport(),
        app.discovery.toDiscovery(),
        .{},
        .spec_random,
        cfg,
    );
    errdefer app.factory.deinit();
    try app.factory.selectRuntime(&app.rt);

    const part_impl = app.factory.createParticipantWithConfigOwned(0, &.{}, null, 0, cfg, null) orelse
        return error.ParticipantCreationFailed;
    const part = part_impl.toDDSParticipant();

    if (!chat.zzdds_wasm_chat.ChatMessageTypeSupport.register(part, null, alloc))
        return error.TypeSupportFailed;

    const topic = part.create_topic("ZzddsWasmChat", "zzdds_wasm_chat::ChatMessage", .{}, null, 0);
    if (topic.ptr == dds.dcps.nil_topic.ptr) return error.TopicFailed;
    const pub_h = part.create_publisher(.{}, null, 0);
    const sub_h = part.create_subscriber(.{}, null, 0);
    if (pub_h.ptr == dds.dcps.nil_publisher.ptr or sub_h.ptr == dds.dcps.nil_subscriber.ptr)
        return error.PubSubFailed;

    var w_qos: dds.DDS.DataWriterQos = .{};
    w_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    w_qos.durability.kind = .TRANSIENT_LOCAL_DURABILITY_QOS;
    w_qos.history.kind = .KEEP_LAST_HISTORY_QOS;
    w_qos.history.depth = 32;

    var r_qos: dds.DDS.DataReaderQos = .{};
    r_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    r_qos.durability.kind = .TRANSIENT_LOCAL_DURABILITY_QOS;
    r_qos.history.kind = .KEEP_LAST_HISTORY_QOS;
    r_qos.history.depth = 32;

    const topic_desc = @as(*dds.dcps.TopicImpl, @ptrCast(@alignCast(topic.ptr))).toTopicDescription();
    const writer_h = pub_h.create_datawriter(topic, w_qos, null, 0);
    const reader_h = sub_h.create_datareader(topic_desc, r_qos, null, 0);
    if (writer_h.ptr == dds.dcps.nil_datawriter.ptr or reader_h.ptr == dds.dcps.nil_datareader.ptr)
        return error.EndpointFailed;

    app.writer = chat.zzdds_wasm_chat.ChatMessageDataWriter.init(writer_h, alloc);
    app.reader = chat.zzdds_wasm_chat.ChatMessageDataReader.init(reader_h, alloc);

    const n = @min(name.len, app.sender_name.len);
    @memcpy(app.sender_name[0..n], name[0..n]);
    app.sender_len = n;
    app.next_seq = 1;

    app_ptr = app;
    std.log.info("chat participant initialized as '{s}'", .{app.sender_name[0..app.sender_len]});
}

export fn zzdds_on_recv(src_ip_be: u32, src_port: u16, ptr: [*]const u8, len: usize) void {
    const app = app_ptr orelse return;
    _ = app.transport.onRecvDatagram(ipFromBe(src_ip_be), src_port, ptr[0..len]);
}

export fn chat_tick() i32 {
    const app = app_ptr orelse return -1;
    const drive_res = app.rt.drive(64, 0) catch dds.runtime.DriveResult{};

    var msg: chat.zzdds_wasm_chat.ChatMessage = .{};
    var info: dds.DDS.SampleInfo = .{};
    while (app.reader.take_next_sample(&msg, &info) catch false) {
        if (info.valid_data) {
            const sender = msg.sender.slice();
            const text = msg.text.slice();
            js_on_chat_message(sender.ptr, sender.len, msg.seq, text.ptr, text.len);
        }
        msg = .{};
        info = .{};
    }

    if (drive_res.immediate_work) return 0;
    const now_ns = wasm.wasm_host.monoClock().nowNs();
    return wasm.wasm_host.nextDelayMs(&app.rt, now_ns, 250);
}

export fn chat_send(text_ptr: [*]const u8, text_len: usize) i32 {
    const app = app_ptr orelse return -1;
    const text = text_ptr[0..@min(text_len, 512)];
    const sample: chat.zzdds_wasm_chat.ChatMessage = .{
        .sender = dds.zidl_cdr.BoundedArray(u8, 64).fromSlice(app.sender_name[0..app.sender_len]) catch return -2,
        .seq = app.next_seq,
        .text = dds.zidl_cdr.BoundedArray(u8, 512).fromSlice(text) catch return -3,
    };
    app.next_seq +%= 1;
    app.writer.write(sample, 0) catch return -4;
    _ = app.rt.drive(32, 0) catch {};
    return 0;
}

export fn chat_tx_packets() u32 {
    const app = app_ptr orelse return 0;
    return @truncate(app.transport.txStats().tx_packets);
}

export fn chat_rx_packets() u32 {
    const app = app_ptr orelse return 0;
    return @truncate(app.transport.rxStats().rx_packets);
}
