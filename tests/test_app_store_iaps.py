"""The App Store Connect script never offers the credit packs in China mainland."""
import importlib.util
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("configure_app_store_iaps", ROOT / "scripts" / "configure_app_store_iaps.py")
iaps = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = iaps
spec.loader.exec_module(iaps)


class FakeClient:
    def __init__(self, territories):
        self.territories = territories
        self.posts = []

    def paged_get(self, path, *, params=None):
        assert path == "/v1/territories"
        return [{"type": "territories", "id": territory} for territory in self.territories]

    def request(self, method, path, *, params=None, json_body=None, expected=None):
        self.posts.append((method, path, json_body))
        return iaps.DummyResponse(201, {"data": {"id": "availability"}})


def test_every_territory_but_china_mainland_is_offered_and_new_ones_are_not_added():
    client = FakeClient(["CAN", "CHN", "GBR", "HKG", "JPN", "TWN"])

    territory_ids = iaps.get_territory_ids(client)
    iaps.ensure_availability(client, "iap-1", territory_ids)

    assert territory_ids == ["CAN", "GBR", "HKG", "JPN", "TWN", "USA"]
    [(method, path, body)] = client.posts
    assert (method, path) == ("POST", "/v1/inAppPurchaseAvailabilities")
    data = body["data"]
    assert data["attributes"]["availableInNewTerritories"] is False
    offered = [t["id"] for t in data["relationships"]["availableTerritories"]["data"]]
    assert "CHN" not in offered and "USA" in offered


def test_a_territory_list_that_names_china_mainland_is_refused():
    client = FakeClient([])

    with pytest.raises(iaps.AppStoreConnectError):
        iaps.ensure_availability(client, "iap-1", ["CHN", "USA"])

    assert client.posts == []
