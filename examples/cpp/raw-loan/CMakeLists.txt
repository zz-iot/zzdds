cmake_minimum_required(VERSION 3.14)
project(zzdds_raw_loan_cpp_example CXX C)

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

set(RAW_LOAN_IDL "${CMAKE_CURRENT_SOURCE_DIR}/idl/loaned_ping.idl")

set(TOPIC_FILES
    "${GENERATED_DIR}/loaned_ping.hpp" "${GENERATED_DIR}/loaned_ping_cdr.cpp"
    "${GENERATED_DIR}/loaned_ping_zzdds.hpp" "${GENERATED_DIR}/loaned_ping_zzdds.cpp"
)
add_custom_command(
    OUTPUT ${TOPIC_FILES}
    COMMAND "${ZIDL_EXECUTABLE}" -b cpp --generate-interfaces --cpp-pmr-containers --plugin zzdds
            --plugin-path "zzdds=${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}" -o "${GENERATED_DIR}" "${RAW_LOAN_IDL}"
    DEPENDS "${ZIDL_EXECUTABLE}" "${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}" "${RAW_LOAN_IDL}"
    COMMENT "Generating LoanedPing C++ TypeSupport from loaned_ping.idl"
    VERBATIM
)
add_custom_target(generate_raw_loan_types DEPENDS ${TOPIC_FILES})

add_library(raw_loan_dcps_impl STATIC
    "${ZZDDS_DCPS_IMPL_CPP}"
    "${ZZDDS_ZZDDS_IMPL_CPP}"
    "${GENERATED_DIR}/loaned_ping_cdr.cpp"
    "${GENERATED_DIR}/loaned_ping_zzdds.cpp"
)
add_dependencies(raw_loan_dcps_impl generate_raw_loan_types)
target_include_directories(raw_loan_dcps_impl PUBLIC "${GENERATED_DIR}")
target_link_libraries(raw_loan_dcps_impl PUBLIC ZZDDS::zzdds)

add_executable(raw_loan_pub src/publisher.cpp)
if(MSVC)
    # Native config parsing needs more than MSVC's default 1 MiB stack.
    target_link_options(raw_loan_pub PRIVATE /STACK:8388608)
endif()
target_link_libraries(raw_loan_pub PRIVATE raw_loan_dcps_impl ZZDDS::zzdds)

add_executable(raw_loan_sub src/subscriber.cpp)
if(MSVC)
    # Native config parsing needs more than MSVC's default 1 MiB stack.
    target_link_options(raw_loan_sub PRIVATE /STACK:8388608)
endif()
target_link_libraries(raw_loan_sub PRIVATE raw_loan_dcps_impl ZZDDS::zzdds)
