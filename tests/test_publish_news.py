import copy
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class MorningEditionTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        (self.root / 'scripts').mkdir()
        shutil.copy2(ROOT / 'scripts/publish-news.py', self.root / 'scripts/publish-news.py')
        self.edition = {
            'date': '2026-12-05', 'messageID': 'Sentinel_' + 'a' * 32,
            'items': [{'title': f'Article {i}', 'detail': f'Detail {i}',
                       'url': f'https://example.org/{i}'} for i in range(5)]}
        (self.root / 'daily-news.json').write_text(json.dumps(self.edition))

    def tearDown(self):
        self.temp.cleanup()

    def enrich(self, value):
        candidate = self.root / 'candidate.json'
        candidate.write_text(json.dumps(value))
        return subprocess.run([sys.executable, str(self.root / 'scripts/publish-news.py'),
                               str(candidate), '--enrich-current'], capture_output=True, text=True)

    def test_partial_artwork_preserves_all_five_in_order(self):
        enriched = copy.deepcopy(self.edition)
        enriched['items'][1]['imageURL'] = 'https://example.org/image.jpg'
        enriched['items'][0]['displayTitle'] = 'Tool: Article 0'
        result = self.enrich(enriched)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads((self.root / 'daily-news.json').read_text()), enriched)

    def test_reordering_sent_edition_is_rejected_without_write(self):
        before = (self.root / 'daily-news.json').read_bytes()
        reordered = copy.deepcopy(self.edition)
        reordered['items'][0], reordered['items'][2] = reordered['items'][2], reordered['items'][0]
        result = self.enrich(reordered)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('preserve the exact current edition and its order', result.stderr)
        self.assertEqual((self.root / 'daily-news.json').read_bytes(), before)

    def test_replacing_a_sent_story_is_rejected_without_write(self):
        before = (self.root / 'daily-news.json').read_bytes()
        changed = copy.deepcopy(self.edition)
        changed['items'][3]['url'] = 'https://example.org/replacement'
        result = self.enrich(changed)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.root / 'daily-news.json').read_bytes(), before)
