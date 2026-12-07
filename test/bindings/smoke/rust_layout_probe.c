#include <stddef.h>
#include <stdint.h>
#include "dcps.h"
#include "zzdds.h"
#include "zidl_allocator.h"

typedef struct RustLayoutInfo {
    size_t sz_time;
    size_t off_time_nsec;
    size_t sz_duration;
    size_t sz_sample_info;
    size_t off_si_source_ts;
    size_t off_si_instance_handle;
    size_t off_si_valid_data;
    size_t sz_dw_qos;
    size_t off_dw_reliability;
    size_t off_dw_history;
    size_t off_dw_resource_limits;
    size_t sz_dr_qos;
    size_t off_dr_reliability;
    size_t off_dr_history;
    size_t sz_dp_qos;
    size_t sz_dr_listener;
    size_t off_drl_release;
    size_t off_drl_identity;
    size_t off_drl_retain;
    size_t sz_dr_listener_ex;
    size_t off_drlex_release;
    size_t sz_dp_config;
    size_t off_dpc_transport;
    size_t off_dpc_discovery;
    size_t sz_udp_config;
    size_t off_udp_present;
    size_t sz_zidl_allocator;
    size_t off_za_free;
} RustLayoutInfo;

void zzdds_rust_get_c_layout(RustLayoutInfo *out) {
    out->sz_time = sizeof(DDS_Time_t);
    out->off_time_nsec = offsetof(DDS_Time_t, nanosec);
    out->sz_duration = sizeof(DDS_Duration_t);
    out->sz_sample_info = sizeof(DDS_SampleInfo);
    out->off_si_source_ts = offsetof(DDS_SampleInfo, source_timestamp);
    out->off_si_instance_handle = offsetof(DDS_SampleInfo, instance_handle);
    out->off_si_valid_data = offsetof(DDS_SampleInfo, valid_data);
    out->sz_dw_qos = sizeof(DDS_DataWriterQos);
    out->off_dw_reliability = offsetof(DDS_DataWriterQos, reliability);
    out->off_dw_history = offsetof(DDS_DataWriterQos, history);
    out->off_dw_resource_limits = offsetof(DDS_DataWriterQos, resource_limits);
    out->sz_dr_qos = sizeof(DDS_DataReaderQos);
    out->off_dr_reliability = offsetof(DDS_DataReaderQos, reliability);
    out->off_dr_history = offsetof(DDS_DataReaderQos, history);
    out->sz_dp_qos = sizeof(DDS_DomainParticipantQos);
    out->sz_dr_listener = sizeof(DDS_DataReaderListener);
    out->off_drl_release = offsetof(DDS_DataReaderListener, release_listener_data);
    out->off_drl_identity = offsetof(DDS_DataReaderListener, listener_identity);
    out->off_drl_retain = offsetof(DDS_DataReaderListener, retain_listener_data);
    out->sz_dr_listener_ex = sizeof(zzdds_DataReaderListenerEx);
    out->off_drlex_release = offsetof(zzdds_DataReaderListenerEx, release_listener_data);
    out->sz_dp_config = sizeof(zzdds_DomainParticipantConfig);
    out->off_dpc_transport = offsetof(zzdds_DomainParticipantConfig, transport);
    out->off_dpc_discovery = offsetof(zzdds_DomainParticipantConfig, discovery);
    out->sz_udp_config = sizeof(zzdds_UdpConfig);
    out->off_udp_present = offsetof(zzdds_UdpConfig, _present);
    out->sz_zidl_allocator = sizeof(ZidlAllocator);
    out->off_za_free = offsetof(ZidlAllocator, free);
}
