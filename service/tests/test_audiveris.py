import tempfile
import unittest
from pathlib import Path
from zipfile import ZipFile

from audiveris import ScanError, read_exports


class AudiverisExportsTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.output = Path(directory.name)

    def write_score(self, name, system, measure_count):
        measures = "".join(f'<measure number="{i}"/>' for i in range(measure_count))
        (self.output / name).write_text(f"""
            <score-partwise version="4.0">
              <identification><source>/private/path/input.pdf</source><miscellaneous>
                <miscellaneous-field name="source-file">/private/path/input.pdf</miscellaneous-field>
                <miscellaneous-field name="source-sheet-2">{system}</miscellaneous-field>
              </miscellaneous></identification>
              <part id="P1">{measures}</part>
            </score-partwise>
        """, encoding="utf-8")

    def write_layout(self):
        with ZipFile(self.output / "input.omr", "w") as archive:
            archive.writestr("sheet#2/sheet#2.xml", """
                <sheet>
                  <picture width="1000" height="2000"/>
                  <scale><interline main="20"/></scale>
                  <page><system id="7">
                    <stack left="100" right="450"/>
                    <stack left="450"/>
                    <stack left="700" right="1050"/>
                    <part><staff><lines><line><point x="100" y="300"/><point x="1000" y="380"/></line></lines></staff></part>
                  </system></page>
                </sheet>
            """)

    def test_regions_are_normalized_in_measure_order(self):
        self.write_score("input.mvt2.xml", 7, 3)
        self.write_score("input.mvt10.xml", 8, 1)
        self.write_layout()
        result = read_exports(self.output, "input")
        self.assertEqual(result["schema_version"], 1)
        first, second = result["movements"]
        self.assertEqual(first["id"], 0)
        self.assertNotIn("/private/path", first["musicxml"])
        self.assertIn('name="source-sheet-2">7', first["musicxml"])
        self.assertEqual(first["measure_regions"], [
            {"page_index": 1, "x": 0.1, "y": 0.8, "width": 0.35, "height": 0.06},
            None,
            {"page_index": 1, "x": 0.7, "y": 0.8, "width": 0.3, "height": 0.06},
        ])
        self.assertEqual(second["measure_regions"], [])

    def test_count_mismatch_preserves_musicxml_without_regions(self):
        self.write_score("input.xml", 7, 2)
        self.write_layout()
        movement = read_exports(self.output, "input")["movements"][0]
        self.assertIn("<score-partwise", movement["musicxml"])
        self.assertEqual(movement["measure_regions"], [])

    def test_unreadable_or_missing_musicxml_fails(self):
        with self.assertRaises(ScanError) as absent:
            read_exports(self.output, "input")
        self.assertEqual(absent.exception.code, "no_score")
        (self.output / "input.xml").write_text("<broken", encoding="utf-8")
        with self.assertRaises(ScanError) as invalid:
            read_exports(self.output, "input")
        self.assertEqual(invalid.exception.code, "invalid_score")
