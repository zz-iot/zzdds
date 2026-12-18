cmake_minimum_required(VERSION 3.14)
project(zzdds_discovery_cpp_example CXX C)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

find_package(ZZDDS REQUIRED)

if(NOT DEFINED ZIDL_EXECUTABLE)
    set(ZIDL_EXECUTABLE "${ZZDDS_ZIDL_EXECUTABLE}")
endif()

set(GENERATED_DIR "${CMAKE_CURRENT_BINARY_DIR}/generated")
file(MAKE_DIRECTORY "${GENERATED_DIR}")

set(DISCOVERY_PING_IDL "${CMAKE_CURRENT_SOURCE_DIR}/idl/discovery_ping.idl")

set(TOPIC_FILES
    "${GENERATED_DIR}/discovery_ping.hpp" "${GENERATED_DIR}/discovery_ping_cdr.cpp"
    "${GENERATED_DIR}/discovery_ping_zzdds.hpp" "${GENERATED_DIR}/discovery_ping_zzdds.cpp"
)
add_custom_command(
    OUTPUT ${TOPIC_FILES}
    COMMAND "${ZIDL_EXECUTABLE}" -b cpp --generate-interfaces --cpp-pmr-containers --plugin zzdds
            --plugin-path "zzdds=${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}" -o "${GENERATED_DIR}" "${DISCOVERY_PING_IDL}"
    DEPENDS "${ZIDL_EXECUTABLE}" "${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}" "${DISCOVERY_PING_IDL}"
    COMMENT "Generating DiscoveryPing C++ TypeSupport from discovery_ping.idl"
    VERBATIM
)
add_custom_target(generate_discovery_ping_types DEPENDS ${TOPIC_FILES})

# zzdds's own pre-generated DCPS entity implementation, compiled directly by
# consumers -- see cpp/custom-allocator/CMakeLists.txt's matching comment
# ("three-artifact model": shared lib + these two generated .cpp files + headers).
add_library(discovery_dcps_impl STATIC
    "${ZZDDS_DCPS_IMPL_CPP}"
    "${ZZDDS_ZZDDS_IMPL_CPP}"
    "${GENERATED_DIR}/discovery_ping_cdr.cpp"
    "${GENERATED_DIR}/discovery_ping_zzdds.cpp"
)
add_dependencies(discovery_dcps_impl generate_discovery_ping_types)
target_include_directories(discovery_dcps_impl PUBLIC "${GENERATED_DIR}")
target_link_libraries(discovery_dcps_impl PUBLIC ZZDDS::zzdds)

add_executable(discovery_pub src/publisher.cpp)
if(MSVC)
    # Native config parsing needs more than MSVC's default 1 MiB stack.
    target_link_options(discovery_pub PRIVATE /STACK:8388608)
endif()
target_link_libraries(discovery_pub PRIVATE discovery_dcps_impl ZZDDS::zzdds)

add_executable(discovery_sub src/subscriber.cpp)
if(MSVC)
    # Native config parsing needs more than MSVC's default 1 MiB stack.
    target_link_options(discovery_sub PRIVATE /STACK:8388608)
endif()
target_link_libraries(discovery_sub PRIVATE discovery_dcps_impl ZZDDS::zzdds)
