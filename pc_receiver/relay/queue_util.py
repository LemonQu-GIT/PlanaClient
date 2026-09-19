import asyncio


def _enqueue(queue, message):
    # 容量为 1：满了就丢掉最旧一帧，再放入最新一帧
    while queue.full():
        try:
            queue.get_nowait()
        except asyncio.QueueEmpty:
            break
    queue.put_nowait(message)
