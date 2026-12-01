import json, time, uuid

import rclpy, requests
from rclpy.node import Node
from std_msgs.msg import String

# The model, its address and the system prompt now live on the n8n side, not here.

class LLMNode(Node):
    def __init__(self):
        super().__init__('llm_node')
        self.url = self.declare_parameter('n8n_url', 'http://10.8.0.1:5678/webhook/llm').value
        # Prefix of the n8n memory key. The suffix changes with each new
        # conversation, see on_text.
        self.base = self.declare_parameter('session_id', 'ros-voice').value
        # Silence after which the next conversation starts fresh.
        self.idle = self.declare_parameter('session_timeout', 300.0).value
        self.session = self.last = None
        self.pub = self.create_publisher(String, 'llm_reply', 10)
        self.create_subscription(String, 'user_text', self.on_text, 10)
        self.get_logger().info(f'n8n agent at {self.url} (sessions {self.base}-*)')

    def on_text(self, msg):
        self.get_logger().info(f'Question: {msg.data}')
        # A conversation ends with silence: once self.idle has passed without
        # hearing anything, we switch keys and n8n starts over with an empty memory.
        now = time.monotonic()
        if self.last is None or now - self.last > self.idle:
            self.session = f'{self.base}-{uuid.uuid4().hex[:8]}'
            self.get_logger().info(f'New conversation: {self.session}')
        self.last = now
        reply = ''
        try:
            # timeout (connect, read): when streaming, the second value applies to
            # the wait between two lines, not to the whole response.
            r = requests.post(self.url, timeout=(5, 120), stream=True, json={
                'question': msg.data, 'session_id': self.session})
            r.raise_for_status()
            # NDJSON, one object per line. n8n returns 200 even when the agent
            # fails: the error arrives in the stream, not in the HTTP status code.
            for line in r.iter_lines(decode_unicode=True):
                ev = json.loads(line) if line.strip() else {}
                if ev.get('type') == 'error':
                    raise RuntimeError(ev['content'])
                if ev.get('type') == 'item':
                    reply += ev['content']
        except Exception as e:
            self.get_logger().error(f'n8n error: {e}')
            return
        reply = reply.strip()
        self.get_logger().info(f'Reply: {reply}')
        self.pub.publish(String(data=reply))

def main():
    rclpy.init()
    rclpy.spin(LLMNode())
    rclpy.shutdown()