import unittest
from pathlib import Path

from lupa import lua54

SCRIPT = Path(__file__).resolve().parent.parent / "mod/ue4ss/Mods/dihotbalance/Scripts/balance.lua"


def entry(table, row, field, value, allowed=None):
    return {"table": table, "row": row, "field": field, "value": value} | ({"allowedRange": allowed} if allowed else {})


CATALOG = {"overrides": [
    entry("DT_Balancing_HitscanWeapons", "Ace_Weapon_Base", "DamageBehaviors[BehaviorName=Default].Damage", 50, "0 to 100"),
    entry("DT_Balancing_HitscanWeapons", "Ace_Weapon_Base", "MagSize", 5, "1 to 99"),
    entry("DT_Balancing_HitscanWeapons", "Hans_Weapon_Base", "DamageBehaviors[BehaviorName=Default].Damage", 80, "0 to 200"),
    entry("DT_Ace_ActivesBalancing", "Ace_Active_Base", "Duration", 15, "0 to 60"),
    entry("DT_Ace_ActivesBalancing", "Ace_Active_Base", "Mode", "Pulse"),
    entry("DT_SpyShared_HealthPool", "HealthPool_Low", "HealthPool", 45),
    entry("DT_SpyShared_HealthPool", "HealthPool_Low", "HealthPool_FirstRez", 30),
    entry("DT_SpyShared_HealthPool", "HealthPool_Low", "HealthPool_SecondRez", 20),
    entry("DT_SpyShared_HealthPool", "HealthPool_Low", "HealthPool_ThirdRez", 10),
]}


class BalanceTest(unittest.TestCase):
    def setUp(self):
        self.lua = lua54.LuaRuntime()
        self.balance = self.lua.execute(SCRIPT.read_text())

    def table(self, value):
        return self.lua.table_from(value, recursive=True)

    def to_python(self, value):
        if hasattr(value, "items"):
            items = dict(value.items())
            if items and all(isinstance(key, int) for key in items):
                return [self.to_python(items[index]) for index in sorted(items)]
            return {key: self.to_python(item) for key, item in items.items()}
        return value

    def resolve(self, profile, **request):
        return self.to_python(self.balance.resolve(self.table(CATALOG), self.table(profile), self.table(request)))

    def layer(self, base, *requests):
        return self.to_python(self.balance.layer(self.table(CATALOG), self.table(base), self.table(list(requests))))

    def test_resolve_selects_an_agents_numeric_settings_by_glob(self):
        changes = self.resolve({"overrides": []}, agent="ace", field="*.damage", multiply=1.5)
        self.assertEqual(changes, [entry("DT_Balancing_HitscanWeapons", "Ace_Weapon_Base",
                                         "DamageBehaviors[BehaviorName=Default].Damage", 75)])
        self.assertEqual(len(self.resolve({"overrides": []}, agent="Ace", add=1)), 3)

    def test_resolve_starts_from_the_profile_and_clamps_to_the_allowed_range(self):
        profile = {"overrides": [entry("DT_Balancing_HitscanWeapons", "Ace_Weapon_Base", "MagSize", 60)]}
        self.assertEqual(self.resolve(profile, row="Ace_Weapon_Base", field="MagSize", multiply=2)[0]["value"], 99)

    def test_layer_stacks_requests_in_order_and_keeps_the_base(self):
        base = {"profileName": "Base", "overrides": [entry("DT_Ace_ActivesBalancing", "Ace_Active_Base", "Duration", 10)]}
        profile = self.layer(base,
                             {"row": "Hans_Weapon_Base", "field": "*Damage", "multiply": 0.5},
                             {"row": "Hans_Weapon_Base", "field": "*Damage", "multiply": 0.5},
                             {"field": "Duration", "value": 20})
        self.assertEqual(profile["profileName"], "Base")
        self.assertEqual([item["value"] for item in profile["overrides"]], [20, 20])
        self.assertEqual(self.layer(base)["overrides"], base["overrides"])

    def test_changes_weapons(self):
        weapon = {"overrides": [entry("DT_Balancing_HitscanWeapons", "Ace_Weapon_Base", "MagSize", 9)]}
        health = {"overrides": [entry("DT_SpyShared_HealthPool", "HealthPool_Low", "HealthPool", 300)]}
        empty = {"overrides": []}
        self.assertTrue(self.balance.changes_weapons(self.table(empty), self.table(weapon)))
        self.assertTrue(self.balance.changes_weapons(self.table(weapon), self.table(empty)))
        self.assertFalse(self.balance.changes_weapons(self.table(empty), self.table(health)))

    def test_valid_needs_a_complete_entry_for_every_override(self):
        self.assertTrue(self.balance.valid(self.table(CATALOG)))
        self.assertFalse(self.balance.valid(self.table({"overrides": [{}]})))
        self.assertFalse(self.balance.valid(self.table({"profileName": "no overrides"})))

    def test_health_pool_prefers_the_profile_over_the_catalog(self):
        profile = {"overrides": [entry("DT_SpyShared_HealthPool", "HealthPool_Low", "HealthPool", 300)]}
        pool = self.balance.health_pool(self.table(CATALOG), self.table(profile))
        self.assertEqual([pool[stage] for stage in range(1, 5)], [300, 30, 20, 10])


if __name__ == "__main__":
    unittest.main()
