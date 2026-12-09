import importlib.util
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

SOURCE = Path(__file__).resolve().parents[1] / 'scripts' / 'task-handoffs.py'
spec = importlib.util.spec_from_file_location('task_handoffs', SOURCE)
handoff = importlib.util.module_from_spec(spec)
spec.loader.exec_module(handoff)


class HandoffTests(unittest.TestCase):
    def test_retired_endpoint_never_transmits_or_alters_an_existing_request(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            queue = root / 'dot-handoffs'
            queue.mkdir()
            request = queue / 'test.json'
            request.write_text('historical task data')
            self.assertIsNone(handoff.work(root, 'next'))
            self.assertEqual(handoff.work(root, 'claim', request.stem), {'status': 'disabled'})
            self.assertEqual(handoff.work(root, 'finish', request.stem, 'receipt'), {'status': 'disabled'})
            self.assertEqual(list(queue.iterdir()), [request])
            self.assertEqual(request.read_text(), 'historical task data')
