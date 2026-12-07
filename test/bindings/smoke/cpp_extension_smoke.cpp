// Binding smoke test for zzdds::Publisher::create_datawriter_ex and
// zzdds::Subscriber::create_datareader_ex through the installed C++ binding
// (zzdds_cpp.hpp's *Support wrappers). Compiled and run by
// `zig build test-bindings -Dcpp-binding=true`.
//
// Checks, for each side:
//   - the publisher/subscriber from create_publisher/create_subscriber upcasts
//     to the zzdds extension class (PublisherSupport/SubscriberSupport);
//   - the entity created with an extended listener receives its matched
//     callback and, with RELIABLE QoS on both sides, the reliable-ready
//     callback once the AckNack/Heartbeat handshake completes;
//   - the entity passed to the matched callback is the same C++ object the
//     application holds (one wrapper per entity; the extended-listener
//     bridges once built a separate base wrapper);
//   - that entity upcasts to zzdds::DataWriterImpl / zzdds::DataReaderImpl;
//   - a ContentFilteredTopic upcasts to zzdds::ContentFilteredTopicImpl, whose
//     set_filter_expression changes the filter without unmatching its reader;
//   - the incompatible-QoS statuses' per-policy counts come back through the
//     getters (the core allocates them, the binding copies and frees them).
#include "zzdds_cpp.hpp"

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <memory>
#include <mutex>
#include <thread>

#define CHECK(cond)                                                                   \
    do {                                                                              \
        if (!(cond)) {                                                                \
            std::fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, #cond); \
            std::exit(1);                                                             \
        }                                                                             \
    } while (0)

namespace {

// zzdds creates every entity as its zzdds extension class, so without RTTI
// (this test is also built with -fno-rtti) a static cast reaches that API.
template <typename To, typename From>
std::shared_ptr<To> as_zzdds(const std::shared_ptr<From>& p) {
#if defined(__cpp_rtti) || defined(__GXX_RTTI) || defined(_CPPRTTI)
    return std::dynamic_pointer_cast<To>(p);
#else
    return std::static_pointer_cast<To>(p);
#endif
}

class WriterListener : public ::zzdds::DataWriterListenerExBase {
public:
    void on_publication_matched(std::shared_ptr<::DDS::DataWriter> writer, ::DDS::PublicationMatchedStatus status) override {
        std::lock_guard<std::mutex> lock(mu);
        if (status.current_count > 0) matched_writer = writer;
    }
    void on_reliable_reader_ready(::DDS::InstanceHandle_t, bool is_ready) override {
        if (is_ready) ready = true;
    }
    std::mutex mu;
    std::shared_ptr<::DDS::DataWriter> matched_writer;
    std::atomic<bool> ready{false};
};

class ReaderListener : public ::zzdds::DataReaderListenerExBase {
public:
    void on_subscription_matched(std::shared_ptr<::DDS::DataReader> reader, ::DDS::SubscriptionMatchedStatus status) override {
        std::lock_guard<std::mutex> lock(mu);
        if (status.current_count > 0) matched_reader = reader;
    }
    void on_reliable_writer_ready(::DDS::InstanceHandle_t, bool is_ready) override {
        if (is_ready) ready = true;
    }
    std::mutex mu;
    std::shared_ptr<::DDS::DataReader> matched_reader;
    std::atomic<bool> ready{false};
};

class DiscoveryListener : public ::zzdds::DiscoveryStatusListenerBase {
public:
    void on_discovery_status(std::shared_ptr<::DDS::DomainParticipant> participant, ::zzdds::DiscoveryStatus status) override {
        std::lock_guard<std::mutex> lock(mu);
        if (calls++ == 0) {
            first = status;
            first_participant = participant;
        }
    }
    std::mutex mu;
    unsigned calls = 0;
    ::zzdds::DiscoveryStatus first{};
    std::shared_ptr<::DDS::DomainParticipant> first_participant;
};

template <typename Pred>
bool wait_until(Pred pred) {
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(20);
    while (std::chrono::steady_clock::now() < deadline) {
        if (pred()) return true;
        std::this_thread::sleep_for(std::chrono::milliseconds(20));
    }
    return pred();
}

} // namespace

int main() {
    const char *base = std::getenv("ZZDDS_TEST_DOMAIN_BASE");
    const ::DDS::DomainId_t domain = base ? std::atoi(base) : 100;

    auto factory = zzdds::DomainParticipantFactory::create();
    CHECK(factory);
    auto dp_w = factory->create_participant(domain, ::DDS::DomainParticipantQos::default_value(), nullptr, 0);
    auto dp_r = factory->create_participant(domain, ::DDS::DomainParticipantQos::default_value(), nullptr, 0);
    CHECK(dp_w && dp_r);

    // zzdds::DomainParticipant's discovery status: without the broker,
    // DISABLED, and the readiness wait UNSUPPORTED.
    auto zdp = as_zzdds<::zzdds::DomainParticipantImpl>(dp_w);
    CHECK(zdp);
    ::zzdds::DiscoveryStatus status{};
    status.revision = 99;
    CHECK(zdp->get_discovery_status(status) == ::DDS::RETCODE_OK);
    CHECK(status.phase == ::zzdds::DiscoveryPhase::DISCOVERY_DISABLED);
    CHECK(status.current_failure == ::zzdds::DiscoveryFailure::DISCOVERY_NO_FAILURE);
    CHECK(status.view == ::zzdds::BrokerViewPolicy::BROKER_VIEW_ALL);
    CHECK(status.revision == 0 && !status.ready && !status.has_session);
    CHECK(zdp->wait_discovery_ready(::DDS::Duration_t{0, 0}) == ::DDS::RETCODE_UNSUPPORTED);
    // Its listener is told the status once installed, with the participant
    // the application holds.
    auto discovery_listener = std::make_shared<DiscoveryListener>();
    CHECK(zdp->set_discovery_listener(discovery_listener) == ::DDS::RETCODE_OK);
    CHECK(wait_until([&] {
        std::lock_guard<std::mutex> lock(discovery_listener->mu);
        return discovery_listener->calls > 0;
    }));
    {
        std::lock_guard<std::mutex> lock(discovery_listener->mu);
        CHECK(discovery_listener->first.phase == ::zzdds::DiscoveryPhase::DISCOVERY_DISABLED);
        CHECK(discovery_listener->first.revision == 0);
        CHECK(discovery_listener->first_participant == dp_w);
        discovery_listener->first_participant.reset();
    }
    CHECK(zdp->get_discovery_listener() == discovery_listener);
    CHECK(zdp->set_discovery_listener(nullptr) == ::DDS::RETCODE_OK);
    CHECK(zdp->get_discovery_listener() == nullptr);

    auto topic_w = dp_w->create_topic("CppExtensionSmoke", "CppExtensionSmokeType",
                                      ::DDS::TopicQos::default_value(), nullptr, 0);
    auto topic_r = dp_r->create_topic("CppExtensionSmoke", "CppExtensionSmokeType",
                                      ::DDS::TopicQos::default_value(), nullptr, 0);
    CHECK(topic_w && topic_r);

    auto pub = dp_w->create_publisher(::DDS::PublisherQos::default_value(), nullptr, 0);
    auto sub = dp_r->create_subscriber(::DDS::SubscriberQos::default_value(), nullptr, 0);
    CHECK(pub && sub);
    auto zpub = as_zzdds<::zzdds::PublisherImpl>(pub);
    auto zsub = as_zzdds<::zzdds::SubscriberImpl>(sub);
    CHECK(zpub && zsub);

    // RELIABLE on both sides, so the readiness callbacks wait for the
    // AckNack/Heartbeat handshake (BEST_EFFORT would make them fire at match).
    auto dr_qos = ::DDS::DataReaderQos::default_value();
    dr_qos.reliability.kind = ::DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;
    auto dw_qos = ::DDS::DataWriterQos::default_value();
    dw_qos.reliability.kind = ::DDS::ReliabilityQosPolicyKind::RELIABLE_RELIABILITY_QOS;

    auto rlistener = std::make_shared<ReaderListener>();
    auto dr = zsub->create_datareader_ex(
        std::static_pointer_cast<::zzdds::TopicImpl>(topic_r)->as_topic_description(),
        dr_qos, rlistener, ::DDS::SUBSCRIPTION_MATCHED_STATUS);
    CHECK(dr);
    CHECK(as_zzdds<::zzdds::DataReaderImpl>(dr));

    auto wlistener = std::make_shared<WriterListener>();
    auto dw = zpub->create_datawriter_ex(topic_w, dw_qos, wlistener, ::DDS::PUBLICATION_MATCHED_STATUS);
    CHECK(dw);
    CHECK(as_zzdds<::zzdds::DataWriterImpl>(dw));
    CHECK(dw->get_publisher() == pub);

    CHECK(wait_until([&] { std::lock_guard<std::mutex> l(wlistener->mu); return wlistener->matched_writer != nullptr; }));
    CHECK(wait_until([&] { std::lock_guard<std::mutex> l(rlistener->mu); return rlistener->matched_reader != nullptr; }));
    CHECK(wait_until([&] { return wlistener->ready.load(); }));
    CHECK(wait_until([&] { return rlistener->ready.load(); }));
    {
        std::lock_guard<std::mutex> l(wlistener->mu);
        CHECK(wlistener->matched_writer == dw);
    }
    {
        std::lock_guard<std::mutex> l(rlistener->mu);
        CHECK(rlistener->matched_reader == dr);
    }

    // zzdds::ContentFilteredTopic::set_filter_expression: a reader on the
    // filtered topic keeps its match across an expression change.
    auto cft = dp_r->create_contentfilteredtopic("CppExtensionSmokeFiltered", topic_r, "id > 10", {});
    CHECK(cft);
    auto zcft = as_zzdds<::zzdds::ContentFilteredTopicImpl>(cft);
    CHECK(zcft);
    auto cft_reader = sub->create_datareader(cft, dr_qos, nullptr, 0);
    CHECK(cft_reader);
    CHECK(wait_until([&] {
        ::DDS::SubscriptionMatchedStatus st{};
        return cft_reader->get_subscription_matched_status(st) == ::DDS::RETCODE_OK && st.current_count == 1;
    }));
    CHECK(zcft->set_filter_expression("id < %0", {"5"}) == ::DDS::RETCODE_OK);
    CHECK(cft->get_filter_expression() == "id < %0");
    ::DDS::StringSeq params;
    CHECK(cft->get_expression_parameters(params) == ::DDS::RETCODE_OK);
    CHECK(params.size() == 1 && params[0] == "5");
    CHECK(zcft->set_filter_expression("id < < 5", {}) == ::DDS::RETCODE_BAD_PARAMETER);
    CHECK(cft->get_filter_expression() == "id < %0");
    {
        ::DDS::SubscriptionMatchedStatus st{};
        CHECK(cft_reader->get_subscription_matched_status(st) == ::DDS::RETCODE_OK);
        CHECK(st.current_count == 1 && st.total_count == 1);
    }
    CHECK(sub->delete_datareader(cft_reader) == ::DDS::RETCODE_OK);
    CHECK(dp_r->delete_contentfilteredtopic(cft) == ::DDS::RETCODE_OK);

    // A BEST_EFFORT writer cannot serve the RELIABLE reader: both sides count
    // it against RELIABILITY in their statuses' policies.
    auto be_qos = ::DDS::DataWriterQos::default_value();
    be_qos.reliability.kind = ::DDS::ReliabilityQosPolicyKind::BEST_EFFORT_RELIABILITY_QOS;
    auto be_writer = pub->create_datawriter(topic_w, be_qos, nullptr, 0);
    CHECK(be_writer);
    auto counts_reliability = [](const ::DDS::QosPolicyCountSeq& policies) {
        return policies.size() == 1 && policies[0].policy_id == ::DDS::RELIABILITY_QOS_POLICY_ID &&
               policies[0].count >= 1;
    };
    CHECK(wait_until([&] {
        ::DDS::RequestedIncompatibleQosStatus st{};
        return dr->get_requested_incompatible_qos_status(st) == ::DDS::RETCODE_OK && counts_reliability(st.policies);
    }));
    CHECK(wait_until([&] {
        ::DDS::OfferedIncompatibleQosStatus st{};
        return be_writer->get_offered_incompatible_qos_status(st) == ::DDS::RETCODE_OK && counts_reliability(st.policies);
    }));
    CHECK(pub->delete_datawriter(be_writer) == ::DDS::RETCODE_OK);

    CHECK(pub->delete_datawriter(dw) == ::DDS::RETCODE_OK);
    CHECK(sub->delete_datareader(dr) == ::DDS::RETCODE_OK);
    CHECK(dp_w->delete_contained_entities() == ::DDS::RETCODE_OK);
    CHECK(dp_r->delete_contained_entities() == ::DDS::RETCODE_OK);
    CHECK(factory->delete_participant(dp_w) == ::DDS::RETCODE_OK);
    CHECK(factory->delete_participant(dp_r) == ::DDS::RETCODE_OK);
    CHECK(factory->destroy() == ::DDS::RETCODE_OK);

    // A factory of one's own: the strict destroy refuses while a participant
    // remains; dropping the owner deletes it (the finalizer).
    {
        auto own = zzdds::DomainParticipantFactory::create();
        CHECK(own);
        auto dp = own->create_participant(domain, ::DDS::DomainParticipantQos::default_value(), nullptr, 0);
        CHECK(dp);
        CHECK(own->destroy() == ::DDS::RETCODE_PRECONDITION_NOT_MET);
    }

    // A loan outlives the cascade that deletes its writer: dropping the owner
    // deletes the writer, whose wrapper still returns the loan, freeing it.
    {
        std::shared_ptr<::DDS::DataWriter> loaned;
        DDS_OctetSeq loan{};
        {
            auto own = zzdds::DomainParticipantFactory::create();
            CHECK(own);
            auto dp = own->create_participant(domain, ::DDS::DomainParticipantQos::default_value(), nullptr, 0);
            CHECK(dp);
            auto t = dp->create_topic("CppLoanCascade", "CppLoanCascadeType", ::DDS::TopicQos::default_value(), nullptr, 0);
            auto p = dp->create_publisher(::DDS::PublisherQos::default_value(), nullptr, 0);
            CHECK(t && p);
            loaned = p->create_datawriter(t, ::DDS::DataWriterQos::default_value(), nullptr, 0);
            CHECK(loaned);
            CHECK(loaned->loan_raw(4, loan) == ::DDS::RETCODE_OK);
        }
        CHECK(loaned->get_publisher() == nullptr);
        CHECK(loaned->assert_liveliness() == ::DDS::RETCODE_ALREADY_DELETED);
        CHECK(loaned->return_loan_raw(loan) == ::DDS::RETCODE_OK);
    }

    // The process-wide factory: one borrowed wrapper until delete_instance,
    // which refuses while it has participants; dropping it releases nothing.
    CHECK(::DDS::DomainParticipantFactory::delete_instance() == ::DDS::RETCODE_OK);
    {
        auto inst = ::DDS::DomainParticipantFactory::get_instance();
        CHECK(inst);
        CHECK(::DDS::DomainParticipantFactory::get_instance() == inst);
        auto dp = inst->create_participant(domain, ::DDS::DomainParticipantQos::default_value(), nullptr, 0);
        CHECK(dp);
        CHECK(::DDS::DomainParticipantFactory::delete_instance() == ::DDS::RETCODE_PRECONDITION_NOT_MET);
        CHECK(inst->delete_contained_entities() == ::DDS::RETCODE_OK);
    }
    CHECK(::DDS::DomainParticipantFactory::delete_instance() == ::DDS::RETCODE_OK);

    // A runtime of one's own: a manual one runs the factory's participants
    // only in drive(). The factory's getter hands back the owner's object,
    // and dropping the owner releases only its hold: the factory keeps the
    // runtime until it lets go, and the last participant's deletion
    // finishes it.
    {
        auto own = zzdds::DomainParticipantFactory::create();
        CHECK(own);
        auto cfg = ::zzdds::RuntimeConfig::default_value();
        cfg.mode = ::zzdds::RuntimeMode::RUNTIME_MODE_MANUAL;
        auto rt = ::zzdds::ExecutionRuntime::create(cfg);
        CHECK(rt);
        CHECK(rt->get_mode() == ::zzdds::RuntimeMode::RUNTIME_MODE_MANUAL);
        CHECK(own->set_default_runtime(rt) == ::DDS::RETCODE_OK);
        CHECK(own->get_default_runtime() == rt);
        auto w = own->create_participant(domain, ::DDS::DomainParticipantQos::default_value(), nullptr, 0);
        auto r = own->create_participant(domain, ::DDS::DomainParticipantQos::default_value(), nullptr, 0);
        CHECK(w && r);
        auto tw = w->create_topic("CppRuntime", "CppRuntimeType", ::DDS::TopicQos::default_value(), nullptr, 0);
        auto tr = r->create_topic("CppRuntime", "CppRuntimeType", ::DDS::TopicQos::default_value(), nullptr, 0);
        auto writer = w->create_publisher(::DDS::PublisherQos::default_value(), nullptr, 0)
                          ->create_datawriter(tw, ::DDS::DataWriterQos::default_value(), nullptr, 0);
        auto reader = r->create_subscriber(::DDS::SubscriberQos::default_value(), nullptr, 0)
                          ->create_datareader(std::static_pointer_cast<::zzdds::TopicImpl>(tr)->as_topic_description(),
                                              ::DDS::DataReaderQos::default_value(), nullptr, 0);
        CHECK(writer && reader);
        ::zzdds::DriveResult result{};
        ::DDS::PublicationMatchedStatus status{};
        for (int i = 0; status.current_count == 0; ++i) {
            CHECK(i < 1000); // 20 s
            CHECK(rt->drive(64, ::DDS::Duration_t{0, 20000000u}, result) == ::DDS::RETCODE_OK);
            CHECK(writer->get_publication_matched_status(status) == ::DDS::RETCODE_OK);
        }
        CHECK(rt->destroy() == ::DDS::RETCODE_PRECONDITION_NOT_MET);
        std::weak_ptr<::zzdds::ExecutionRuntime> weak = rt;
        rt.reset();
        CHECK(weak.expired());
        // The factory still holds it: a borrowed wrapper, which releases
        // nothing when dropped.
        CHECK(own->get_default_runtime()->get_state() == ::zzdds::RuntimeState::RUNTIME_STATE_RUNNING);
        CHECK(own->set_default_runtime(nullptr) == ::DDS::RETCODE_OK);
        CHECK(own->get_default_runtime() == nullptr);
        CHECK(w->delete_contained_entities() == ::DDS::RETCODE_OK);
        CHECK(r->delete_contained_entities() == ::DDS::RETCODE_OK);
        CHECK(own->delete_contained_entities() == ::DDS::RETCODE_OK);
    }
    std::printf("cpp_extension_smoke: OK\n");
    return 0;
}
