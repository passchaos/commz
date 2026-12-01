"""Minimal rclpy AddTwoInts service used by the ROS 2 service interop test."""

import sys

import rclpy
from rclpy.node import Node
from example_interfaces.srv import AddTwoInts


class Server(Node):
    def __init__(self, service_name):
        super().__init__('ddsz_add_two_ints_server')
        self.srv = self.create_service(AddTwoInts, service_name, self.cb)

    def cb(self, request, response):
        response.sum = request.a + request.b
        self.get_logger().info(f'request {request.a} + {request.b} -> {response.sum}')
        return response


def main():
    service_name = sys.argv[1] if len(sys.argv) > 1 else 'add_two_ints'
    rclpy.init()
    node = Server(service_name)
    try:
        rclpy.spin(node)
    except KeyboardInterrupt:
        pass
    finally:
        node.destroy_node()
        rclpy.shutdown()


if __name__ == '__main__':
    main()
