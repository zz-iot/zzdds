//! Zenzen DDS DCPS public API surface.
//!
//! Import via:  const dcps = @import("zzdds").dcps;

pub const DomainParticipantFactoryImpl = @import("factory.zig").DomainParticipantFactoryImpl;
pub const DomainParticipantImpl = @import("participant.zig").DomainParticipantImpl;
pub const TypeSupport = @import("participant.zig").TypeSupport;
pub const FieldAccess = @import("dynamic_field.zig").FieldAccess;
pub const SharedGraph = @import("dynamic_field.zig").SharedGraph;
pub const PublisherImpl = @import("publisher.zig").PublisherImpl;
pub const SubscriberImpl = @import("subscriber.zig").SubscriberImpl;
pub const SubscriberParticipantCbs = @import("subscriber.zig").ParticipantCbs;
pub const DataWriterImpl = @import("writer.zig").DataWriterImpl;
pub const DataReaderImpl = @import("reader.zig").DataReaderImpl;
pub const PendingChange = @import("reader.zig").PendingChange;
pub const CoherentWipEntry = @import("reader.zig").CoherentWipEntry;
pub const TakenSample = @import("reader.zig").TakenSample;
pub const TopicImpl = @import("topic.zig").TopicImpl;
pub const ContentFilteredTopicImpl = @import("topic.zig").ContentFilteredTopicImpl;
pub const TopicUse = @import("topic.zig").TopicUse;
pub const filter = @import("filter.zig");
pub const waitset = @import("waitset.zig");
pub const WaitSetImpl = @import("waitset.zig").WaitSetImpl;
pub const GuardConditionImpl = @import("waitset.zig").GuardConditionImpl;
pub const StatusConditionImpl = @import("waitset.zig").StatusConditionImpl;
pub const ReadConditionImpl = @import("waitset.zig").ReadConditionImpl;
pub const QueryConditionImpl = @import("waitset.zig").QueryConditionImpl;
pub const DataNotifyFn = @import("waitset.zig").DataNotifyFn;
pub const WakeupHandle = @import("waitset.zig").WakeupHandle;

// Nil (no-op) listener singletons — pass these wherever a listener is required
// but no callbacks are needed.
pub const nil_dp_listener = @import("nil.zig").nil_dp_listener;
pub const nil_pub_listener = @import("nil.zig").nil_pub_listener;
pub const nil_sub_listener = @import("nil.zig").nil_sub_listener;
pub const nil_topic_listener = @import("nil.zig").nil_topic_listener;
pub const nil_dw_listener = @import("nil.zig").nil_dw_listener;
pub const nil_dr_listener = @import("nil.zig").nil_dr_listener;
pub const nil_topic_description = @import("nil.zig").nil_topic_description;
pub const nil_participant = @import("nil.zig").nil_participant;

// Nil entity singletons and pointer sentinel.
pub const NIL_PTR = @import("nil.zig").NIL_PTR;
pub const nil_datawriter = @import("nil.zig").nil_datawriter;
pub const nil_datareader = @import("nil.zig").nil_datareader;
pub const nil_status_condition = @import("nil.zig").nil_status_condition;
pub const nil_entity = @import("nil.zig").nil_entity;
pub const nil_publisher = @import("nil.zig").nil_publisher;
pub const nil_subscriber = @import("nil.zig").nil_subscriber;
pub const nil_topic = @import("nil.zig").nil_topic;
pub const nil_cft = @import("nil.zig").nil_cft;
pub const nil_multitopic = @import("nil.zig").nil_multitopic;
pub const nil_condition = @import("nil.zig").nil_condition;
pub const nil_readcondition = @import("nil.zig").nil_readcondition;
pub const nil_querycondition = @import("nil.zig").nil_querycondition;
pub const nil_waitset = @import("nil.zig").nil_waitset;
pub const nil_guardcondition = @import("nil.zig").nil_guardcondition;
pub const nil_factory = @import("nil.zig").nil_factory;
pub const execution_runtime = @import("execution_runtime.zig");
