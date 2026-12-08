#include <stdio.h>
#include <stddef.h>
#include <nvml.h>
int main(void) { printf("{\"size\":%zu,\"domain\":%zu,\"bus_id\":%zu}\n",sizeof(nvmlPciInfo_t),offsetof(nvmlPciInfo_t,domain),offsetof(nvmlPciInfo_t,busId)); return 0; }
