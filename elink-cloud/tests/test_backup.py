import sqlite3
import tempfile
import unittest
from contextlib import closing
from datetime import date, timedelta
from pathlib import Path

from backup import backup


class BackupTests(unittest.TestCase):
    def test_live_wal_retention_and_retry(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "data").mkdir()
            database = root / "data/usage.db"
            today = date(2026, 1, 4)
            copies = root / "backups"
            with closing(sqlite3.connect(database, isolation_level=None)) as db:
                db.execute("PRAGMA journal_mode=WAL")
                db.execute("CREATE TABLE accounts (id INTEGER PRIMARY KEY)")
                for age in range(15, -1, -1):
                    db.execute("INSERT INTO accounts VALUES (?)", (age,))
                    backup(root, today - timedelta(days=age))
                db.execute("INSERT INTO accounts VALUES (16)")
                backup(root, today)
                self.assertEqual(
                    {p.name for p in copies.iterdir()},
                    {f"usage-{today - timedelta(days=i)}.db" for i in range(14)},
                )
            latest = copies / f"usage-{today}.db"
            with closing(sqlite3.connect(latest)) as restored:
                self.assertEqual(restored.execute("SELECT count(*) FROM accounts").fetchone(), (17,))

            database.rename(root / "original.db")
            with self.assertRaises(sqlite3.OperationalError):
                backup(root, today)
            self.assertFalse(database.exists())
            self.assertTrue(latest.exists())
