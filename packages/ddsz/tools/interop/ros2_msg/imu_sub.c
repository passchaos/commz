// CycloneDDS subscriber for the real ROS 2 `sensor_msgs/msg/Imu` IDL type.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <dds/dds.h>
#include "sensor_msgs/msg/Imu.h"

static int check(const sensor_msgs_msg_Imu *sample) {
    if (sample->header.stamp.sec != 1234 || sample->header.stamp.nanosec != 5678) return 0;
    if (strcmp(sample->header.frame_id, "imu_link") != 0) return 0;
    if (fabs(sample->orientation.x - 0.1) > 1e-12) return 0;
    if (fabs(sample->orientation.y - 0.2) > 1e-12) return 0;
    if (fabs(sample->orientation.z - 0.3) > 1e-12) return 0;
    if (fabs(sample->orientation.w - 0.9) > 1e-12) return 0;
    for (int i = 0; i < 9; i++) {
        if (fabs(sample->orientation_covariance[i] - (1.5 + i)) > 1e-12) return 0;
        if (fabs(sample->angular_velocity_covariance[i] - (10.5 + i)) > 1e-12) return 0;
        if (fabs(sample->linear_acceleration_covariance[i] - (20.5 + i)) > 1e-12) return 0;
    }
    if (fabs(sample->angular_velocity.x - 0.01) > 1e-12) return 0;
    if (fabs(sample->angular_velocity.y - 0.02) > 1e-12) return 0;
    if (fabs(sample->angular_velocity.z - 0.03) > 1e-12) return 0;
    if (fabs(sample->linear_acceleration.x - 1.1) > 1e-12) return 0;
    if (fabs(sample->linear_acceleration.y - 2.2) > 1e-12) return 0;
    if (fabs(sample->linear_acceleration.z - 3.3) > 1e-12) return 0;
    return 1;
}

int main(int argc, char **argv) {
    const char *topic_name = argc > 1 ? argv[1] : "ddsz/ros2_imu";
    int seconds = argc > 2 ? atoi(argv[2]) : 5;
    dds_domainid_t domain = argc > 3 ? (dds_domainid_t)atoi(argv[3]) : 0;

    dds_entity_t pp = dds_create_participant(domain, NULL, NULL);
    dds_entity_t topic = dds_create_topic(pp, &sensor_msgs_msg_Imu_desc, topic_name, NULL, NULL);
    dds_qos_t *qos = dds_create_qos();
    dds_qset_reliability(qos, DDS_RELIABILITY_RELIABLE, DDS_SECS(1));
    dds_qset_history(qos, DDS_HISTORY_KEEP_LAST, 32);
    dds_entity_t rd = dds_create_reader(pp, topic, qos, NULL);
    dds_delete_qos(qos);

    long got = 0;
    long wrong = 0;
    dds_time_t deadline = dds_time() + DDS_SECS(seconds);
    while (dds_time() < deadline) {
        void *samples[1] = { 0 };
        dds_sample_info_t infos[1];
        dds_return_t n = dds_take(rd, samples, infos, 1, 1);
        if (n > 0) {
            if (infos[0].valid_data) {
                got++;
                if (!check((const sensor_msgs_msg_Imu *) samples[0])) wrong++;
            }
            dds_return_loan(rd, samples, n);
        } else {
            dds_sleepfor(DDS_MSECS(2));
        }
    }
    printf("ROS2_IMU_SUB received=%ld wrong=%ld\n", got, wrong);
    dds_delete(pp);
    return 0;
}
