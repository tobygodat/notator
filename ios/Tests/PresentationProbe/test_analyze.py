import unittest

from analyze import classify


class PresentationClassification(unittest.TestCase):
    def setUp(self):
        self.trial = dict(commit=0.986, release=0.9993, gpuEnd=0.9998,
                          interval=1/120, edge=1.0, presented=1.00003)

    def test_one_refresh_is_distinguishable_from_jitter(self):
        self.assertEqual(classify(self.trial), "hit")
        self.assertEqual(classify(dict(self.trial, presented=1+1/120)), "miss")
        early = dict(self.trial, release=0.991, gpuEnd=0.9912, presented=1-1/120)
        self.assertEqual(classify(early), "earlier than projected")

    def test_bad_samples_cannot_count_as_hits(self):
        for change, expected in [
            (dict(commit=0), "unsubmitted"),
            (dict(release=0), "unreleased"),
            (dict(presented=0), "skipped"),
            (dict(gpuEnd=0.999), "invalid"),
            (dict(gpuEnd=1.001), "invalid"),
            (dict(interval=1/60), "off cadence"),
            (dict(release=1.00001, gpuEnd=1.00002), "late signal"),
        ]:
            self.assertEqual(classify(dict(self.trial, **change)), expected)
        del self.trial["presented"]
        self.assertEqual(classify(self.trial), "missing")


if __name__ == "__main__":
    unittest.main()
