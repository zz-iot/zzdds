cmake_minimum_required(VERSION 3.14)
project(zzdds_raw_loan_c_example C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

find_package(ZZDDS REQUIRED)

# See c/hello_world/CMakeLists.txt's matching comment: zzdds's own
# build.zig.zon pins zidl to a tagged release URL, which can lag behind a
# zidl checkout with unreleased fixes. Override with -DZIDL_EXECUTABLE=...
# to build against a newer local zidl.
if(NOT DEFINED ZIDL_EXECUTABLE)
    set(ZIDL_EXECUTABLE "${ZZDDS_ZIDL_EXECUTABLE}")
endif()

set(GENERATED_DIR "${CMAKE_CURRENT_BINARY_DIR}/generated")
file(MAKE_DIRECTORY "${GENERATED_DIR}")

set(RAW_LOAN_IDL "${CMAKE_CURRENT_SOURCE_DIR}/idl/loaned_ping.idl")

set(TOPIC_FILES
    "${GENERATED_DIR}/loaned_ping.h" "${GENERATED_DIR}/loaned_ping_cdr.c"
    "${GENERATED_DIR}/loaned_ping_zzdds.h" "${GENERATED_DIR}/loaned_ping_zzdds.c"
)
add_custom_command(
    OUTPUT ${TOPIC_FILES}
    COMMAND "${ZIDL_EXECUTABLE}" -b c --plugin zzdds
            --plugin-path "zzdds=${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}" -o "${GENERATED_DIR}" "${RAW_LOAN_IDL}"
    DEPENDS "${ZIDL_EXECUTABLE}" "${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}" "${RAW_LOAN_IDL}"
    COMMENT "Generating LoanedPing TypeSupport from loaned_ping.idl"
    VERBATIM
)
add_custom_target(generate_raw_loan_types DEPENDS ${TOPIC_FILES})

add_library(raw_loan_types STATIC "${GENERATED_DIR}/loaned_ping_cdr.c" "${GENERATED_DIR}/loaned_ping_zzdds.c")
add_dependencies(raw_loan_types generate_raw_loan_types)
target_include_directories(raw_loan_types PUBLIC "${GENERATED_DIR}")
target_link_libraries(raw_loan_types PUBLIC ZZDDS::zzdds)

add_executable(raw_loan_pub src/publisher.c)
if(MSVC)
    # Native config parsing needs more than MSVC's default 1 MiB stack.
    target_link_options(raw_loan_pub PRIVATE /STACK:8388608)
endif()
target_link_libraries(raw_loan_pub PRIVATE raw_loan_types ZZDDS::zzdds)

add_executable(raw_loan_sub src/subscriber.c)
if(MSVC)
    # Native config parsing needs more than MSVC's default 1 MiB stack.
    target_link_options(raw_loan_sub PRIVATE /STACK:8388608)
endif()
target_link_libraries(raw_loan_sub PRIVATE raw_loan_types ZZDDS::zzdds)
