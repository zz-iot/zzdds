cmake_minimum_required(VERSION 3.14)
project(zzdds_catchup_cpp_example CXX C)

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

set(CATCHUP_IDL "${CMAKE_CURRENT_SOURCE_DIR}/idl/catchup_sample.idl")

set(TOPIC_FILES
    "${GENERATED_DIR}/catchup_sample.hpp" "${GENERATED_DIR}/catchup_sample_cdr.cpp"
    "${GENERATED_DIR}/catchup_sample_zzdds.hpp" "${GENERATED_DIR}/catchup_sample_zzdds.cpp"
)
add_custom_command(
    OUTPUT ${TOPIC_FILES}
    COMMAND "${ZIDL_EXECUTABLE}" -b cpp --generate-interfaces --cpp-pmr-containers --plugin zzdds
            --plugin-path "zzdds=${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}" -o "${GENERATED_DIR}" "${CATCHUP_IDL}"
    DEPENDS "${ZIDL_EXECUTABLE}" "${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}" "${CATCHUP_IDL}"
    COMMENT "Generating HistoryEvent C++ TypeSupport from catchup_sample.idl"
    VERBATIM
)
add_custom_target(generate_catchup_types DEPENDS ${TOPIC_FILES})

add_library(catchup_dcps_impl STATIC
    "${ZZDDS_DCPS_IMPL_CPP}"
    "${ZZDDS_ZZDDS_IMPL_CPP}"
    "${GENERATED_DIR}/catchup_sample_cdr.cpp"
    "${GENERATED_DIR}/catchup_sample_zzdds.cpp"
)
add_dependencies(catchup_dcps_impl generate_catchup_types)
target_include_directories(catchup_dcps_impl PUBLIC "${GENERATED_DIR}")
target_link_libraries(catchup_dcps_impl PUBLIC ZZDDS::zzdds)

add_executable(catchup_pub src/publisher.cpp)
if(MSVC)
    # Native config parsing needs more than MSVC's default 1 MiB stack.
    target_link_options(catchup_pub PRIVATE /STACK:8388608)
endif()
target_link_libraries(catchup_pub PRIVATE catchup_dcps_impl ZZDDS::zzdds)

add_executable(catchup_sub src/subscriber.cpp)
if(MSVC)
    # Native config parsing needs more than MSVC's default 1 MiB stack.
    target_link_options(catchup_sub PRIVATE /STACK:8388608)
endif()
target_link_libraries(catchup_sub PRIVATE catchup_dcps_impl ZZDDS::zzdds)
