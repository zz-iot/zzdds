cmake_minimum_required(VERSION 3.14)
project(zzdds_integration_liveliness_lost_cpp CXX C)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

if(MSVC)
    # Native config parsing needs more than MSVC's default 1 MiB stack.
    add_link_options(/STACK:8388608)
endif()
set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

find_package(ZZDDS REQUIRED)

if(NOT DEFINED ZIDL_EXECUTABLE)
    set(ZIDL_EXECUTABLE "${ZZDDS_ZIDL_EXECUTABLE}")
endif()

set(GENERATED_DIR "${CMAKE_CURRENT_BINARY_DIR}/generated")
file(MAKE_DIRECTORY "${GENERATED_DIR}")

set(LIVELINESS_EVENT_IDL "${CMAKE_CURRENT_SOURCE_DIR}/idl/liveliness_event.idl")

set(TOPIC_FILES
    "${GENERATED_DIR}/liveliness_event.hpp" "${GENERATED_DIR}/liveliness_event_cdr.cpp"
    "${GENERATED_DIR}/liveliness_event_zzdds.hpp" "${GENERATED_DIR}/liveliness_event_zzdds.cpp"
)
add_custom_command(
    OUTPUT ${TOPIC_FILES}
    COMMAND "${ZIDL_EXECUTABLE}" -b cpp --generate-interfaces --cpp-pmr-containers --plugin zzdds
            --plugin-path "zzdds=${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}" -o "${GENERATED_DIR}" "${LIVELINESS_EVENT_IDL}"
    DEPENDS "${ZIDL_EXECUTABLE}" "${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}" "${LIVELINESS_EVENT_IDL}"
    COMMENT "Generating LivelinessEvent C++ TypeSupport from liveliness_event.idl"
    VERBATIM
)
add_custom_target(generate_liveliness_lost_types DEPENDS ${TOPIC_FILES})

add_library(liveliness_lost_dcps_impl STATIC
    "${ZZDDS_DCPS_IMPL_CPP}"
    "${ZZDDS_ZZDDS_IMPL_CPP}"
    "${GENERATED_DIR}/liveliness_event_cdr.cpp"
    "${GENERATED_DIR}/liveliness_event_zzdds.cpp"
)
add_dependencies(liveliness_lost_dcps_impl generate_liveliness_lost_types)
target_include_directories(liveliness_lost_dcps_impl PUBLIC "${GENERATED_DIR}")
target_link_libraries(liveliness_lost_dcps_impl PUBLIC ZZDDS::zzdds)

add_executable(liveliness_lost_publisher src/publisher.cpp)
target_link_libraries(liveliness_lost_publisher PRIVATE liveliness_lost_dcps_impl ZZDDS::zzdds)

add_executable(liveliness_lost_subscriber src/subscriber.cpp)
target_link_libraries(liveliness_lost_subscriber PRIVATE liveliness_lost_dcps_impl ZZDDS::zzdds)
