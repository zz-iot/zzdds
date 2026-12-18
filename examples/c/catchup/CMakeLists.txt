cmake_minimum_required(VERSION 3.14)
project(zzdds_catchup_c_example C)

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
    "${GENERATED_DIR}/catchup_sample.h" "${GENERATED_DIR}/catchup_sample_cdr.c"
    "${GENERATED_DIR}/catchup_sample_zzdds.h" "${GENERATED_DIR}/catchup_sample_zzdds.c"
)
add_custom_command(
    OUTPUT ${TOPIC_FILES}
    COMMAND "${ZIDL_EXECUTABLE}" -b c --plugin zzdds
            --plugin-path "zzdds=${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}" -o "${GENERATED_DIR}" "${CATCHUP_IDL}"
    DEPENDS "${ZIDL_EXECUTABLE}" "${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}" "${CATCHUP_IDL}"
    COMMENT "Generating HistoryEvent TypeSupport from catchup_sample.idl"
    VERBATIM
)
add_custom_target(generate_catchup_types DEPENDS ${TOPIC_FILES})

add_library(catchup_types STATIC "${GENERATED_DIR}/catchup_sample_cdr.c" "${GENERATED_DIR}/catchup_sample_zzdds.c")
add_dependencies(catchup_types generate_catchup_types)
target_include_directories(catchup_types PUBLIC "${GENERATED_DIR}")
target_link_libraries(catchup_types PUBLIC ZZDDS::zzdds)

add_executable(catchup_pub src/publisher.c)
if(MSVC)
    # Native config parsing needs more than MSVC's default 1 MiB stack.
    target_link_options(catchup_pub PRIVATE /STACK:8388608)
endif()
target_link_libraries(catchup_pub PRIVATE catchup_types ZZDDS::zzdds)

add_executable(catchup_sub src/subscriber.c)
if(MSVC)
    # Native config parsing needs more than MSVC's default 1 MiB stack.
    target_link_options(catchup_sub PRIVATE /STACK:8388608)
endif()
target_link_libraries(catchup_sub PRIVATE catchup_types ZZDDS::zzdds)
