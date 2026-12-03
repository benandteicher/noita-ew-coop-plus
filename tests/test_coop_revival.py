"""Run: python -m pip install lupa==2.6 (or newer); python tests/test_coop_revival.py

Executes production Lua in LuaJIT with two independent mocked engine instances.
No claim of actual Noita engine, controller, inventories, or multiplayer testing.
"""
import pathlib
import os
import re
import struct
import unittest
from collections import deque
from lupa.luajit21 import LuaRuntime
from lupa.luajit21 import LuaError

ROOT = pathlib.Path(__file__).resolve().parents[1]


class Peers:
    def __init__(self, configure="", before_first_snapshot=None):
        self.q, self.peers = deque(), {}
        self.quotes = {}
        for name in ["A", "B"]:
            lua = LuaRuntime(unpack_returned_tuples=True)
            lua.globals().PEER = name
            lua.globals().READ = lambda p: (ROOT / p.removeprefix("mods/")).read_text(encoding="utf-8")
            lua.globals().SEND = lambda method, data, sender=name: self.q.append((sender, method, data))
            lua.execute((ROOT / "tests/coop_fixture.lua").read_text())
            lua.execute(configure)
            lua.execute("load_modules()")
            self.peers[name] = lua
        self.a, self.b = self.peers.values()
        if before_first_snapshot is not None:
            before_first_snapshot(self)
        self.a.execute("coop.on_should_send_updates()")
        self.flush()
        self.b.execute("ctx.cap.coop_revival.dead_ready()")
        self.flush()
        self.a.execute("coop.on_should_send_updates()")
        self.flush()

    def flush(self):
        for _ in range(1000):
            if not self.q:
                return
            sender, method, data = self.q.popleft()
            if method == "emergency_quote_notice" and sender == "A":
                row = self.a.globals().decode(data)
                self.quotes[row[1]] = row[5]
            for name, lua in self.peers.items():
                if name != sender:
                    lua.globals().receive(sender, method, data)
        raise RuntimeError("RPC loop")

    def tick(self, count):
        for _ in range(count):
            for lua in self.peers.values():
                lua.execute("tick()")
            self.flush()

    def state(self, expression):
        return self.a.eval("decode(globals.ew_coop_run_v1)" + expression)


class EmergencyLivesTests(unittest.TestCase):
    configure = """
        fixture_legacy_er = true
        settings.emergency_lives = true
        fixture_identity = { kind = 'new', run = '1111111111111111', rules = '2222222222222222' }
        ctx.cap.run_session = { verified_identity = function() return fixture_identity end }
        if PEER == 'B' then
            globals.ew_coop_death_location = encode({death=1,x=80,y=100,ng=0,mountain=false})
        end
    """
    arrows = (82, 80, 81, 79)
    letters = (26, 4, 22, 7)
    buttons = (11, 13, 12, 14)

    def offer(self, p):
        p.tick(2)
        return p.quotes.get("B")

    def code(self, p, price=2, keys=None):
        quote = self.offer(p)
        self.assertTrue(quote)
        self.assertEqual(quote["price"], price)
        pattern = p.b.eval("""dofile_once(
            'mods/quant.ew/files/system/coop_revival/emergency_patterns.lua').get""")
        return tuple((keys or self.arrows)[i - 1] for i in pattern(quote["tier"], quote["code"]).values())

    def press(self, p, value, input_name="fixture_key"):
        setattr(p.b.globals(), input_name, value)
        p.tick(1)
        setattr(p.b.globals(), input_name, None)

    def sounds(self, lua):
        return lua.eval("""(function()
            local n=0
            for _, sound in ipairs(calls.sounds or {}) do
                if sound[2]=='ui/item_move_success' then
                    assert(sound[1]=='data/audio/Desktop/ui.bank')
                    n=n+1
                end
            end
            return n
        end)()""")

    def request(self, p, price=2, keys=None):
        for key in self.code(p, price, keys):
            self.press(p, key)

    def wait_for_grant(self, p):
        for _ in range(7):
            if p.state(".players.B.pending") is not None:
                return
            p.tick(1)
        self.fail("The checked landing did not receive a host grant")

    def test_legacy_players_and_disabled_or_unverified_worlds(self):
        p = Peers(self.configure)
        self.assertEqual(p.state(".players.A.emergency_lives"), 4)
        self.assertEqual(p.state(".players.B.emergency_lives"), 4)
        for condition in ("settings.emergency_lives=false", "fixture_identity.kind='continue'",
                          "fixture_identity=false", "ctx.proxy_opt.no_notplayer=false"):
            with self.subTest(condition=condition):
                p = Peers(self.configure + condition)
                self.assertFalse(p.state(".rules.emergency_lives"))
                self.assertFalse(self.offer(p))
                self.press(p, 82)
                self.assertFalse(bool(p.b.eval("ctx.coop_emergency_input_block")))

    def test_personal_meter_uses_only_confirmed_balance_and_hides_in_menus(self):
        def meter(lua):
            return [(image.path.split("/")[-1], image.x, image.y)
                    for image in lua.globals().calls.images.values()
                    if "/emergency/gauge-" in image.path]

        p = Peers(self.configure)
        p.tick(1)
        self.assertEqual(meter(p.a), meter(p.b))
        self.assertEqual(meter(p.a)[0], ("gauge-frame.png", 408, 179))
        self.assertTrue(all(x[0] == "gauge-full.png" for x in meter(p.a)[-2:]))
        p.b.execute("screen_w=280; ctx.spectating_over_peer_id='A'")
        p.tick(1)
        self.assertEqual(meter(p.b)[0], ("gauge-frame.png", 261, 179))
        p.b.execute("ctx.is_paused=true; coop.on_inventory_hover_suspend()")
        self.assertEqual(meter(p.b), [])
        p.tick(1)
        self.assertEqual(meter(p.b), [])
        p.b.execute("ctx.is_paused=false")
        self.request(p)
        p.tick(12)
        self.assertEqual([x[0] for x in meter(p.b)[1:]], ["gauge-spent.png"] * 5 + ["gauge-full.png"])
        self.assertTrue(all(x[0] == "gauge-full.png" for x in meter(p.a)[-2:]))
        p.b.execute("fixture_identity=false")
        p.tick(1)
        self.assertEqual(meter(p.b), [])
        disabled = Peers(self.configure + "settings.emergency_lives=false")
        disabled.tick(1)
        self.assertEqual(meter(disabled.a), [])
        self.assertEqual(meter(disabled.b), [])

    def test_gauge_one_frame_three_sections_and_every_quarter_fill(self):
        p = Peers(self.configure)
        for units in range(13):
            p.a.execute(f"""
                local hud=dofile_once('mods/quant.ew/files/system/coop_revival/hud.lua')
                hud.render(1, nil, false, {units}, 12)
            """)
            drawn = list(p.a.globals().calls.images.values())
            images = [im for im in drawn if "/emergency/gauge-" in im.path]
            self.assertEqual((images[0].x, images[0].y, images[0].height / 2), (408, 179, 40))
            halves = [im for im in images if 20 <= im.id <= 25]
            self.assertEqual([im.y for im in halves], [180, 186, 193, 199, 206, 212])
            self.assertEqual(sum(im.height for im in images if im.path.endswith("gauge-full.png")), units)
            self.assertEqual(len(images), 7 + units % 2)
            if units % 2:
                self.assertEqual(next(im.y for im in images if im.id >= 60), halves[5 - units // 2].y + 3)
            self.assertEqual([im.y for im in drawn if 40 <= im.id <= 43], [179, 192, 205, 218])
            self.assertEqual([(im.x, im.y, im.width) for im in drawn if 50 <= im.id <= 55],
                             [(x, y, 2) for y in (186, 199, 212) for x in (409, 414)])
        art = ROOT / "quant.ew/files/system/coop_revival/emergency"
        for name, dimensions in (("frame", (9, 1)), ("full", (7, 6)), ("spent", (7, 6))):
            image = (art / f"gauge-{name}.png").read_bytes()
            self.assertEqual(image[:8], b"\x89PNG\r\n\x1a\n")
            self.assertEqual(struct.unpack(">II", image[16:24]), dimensions)

    def test_wrong_first_retry_and_cancel_leave_balance_and_sound(self):
        p = Peers(self.configure)
        code = self.code(p)
        wrong = next(key for key in self.arrows if key not in (code[0], code[1]))
        self.press(p, wrong)
        self.assertFalse(p.b.eval("ctx.coop_emergency_input_block"))
        self.assertEqual(self.sounds(p.b), 0)
        self.press(p, code[0])
        self.assertTrue(p.b.eval("ctx.coop_emergency_input_block"))
        self.assertEqual(self.sounds(p.b), 1)
        self.press(p, wrong)
        for key in code:
            self.press(p, key)
        self.assertEqual(self.sounds(p.b), 1)
        self.assertIsNone(p.state(".players.B.pending"))
        self.assertEqual(self.code(p), code)
        self.press(p, 64)
        self.assertFalse(p.b.eval("ctx.coop_emergency_input_block"))
        self.assertEqual(p.state(".players.B.emergency_lives"), 4)
        self.assertIsNone(p.b.eval("calls.deserialize"))

    def test_wrong_first_preserves_overlapping_spectator_action(self):
        p = Peers(self.configure)
        code = self.code(p)
        other = next(key for key in self.arrows if key != code[0])
        p.b.globals().settings["quant.ew.rebind_rspectate"] = other
        earlier = p.b.eval("ctx.spectating_over_peer_id")
        self.press(p, other)
        self.assertNotEqual(p.b.eval("ctx.spectating_over_peer_id"), earlier)
        self.assertFalse(p.b.eval("ctx.coop_emergency_input_block"))
        self.press(p, code[0])
        self.assertTrue(p.b.eval("ctx.coop_emergency_input_block"))
        earlier = p.b.eval("ctx.spectating_over_peer_id")
        self.press(p, other)
        self.assertEqual(p.b.eval("ctx.spectating_over_peer_id"), earlier)
        self.press(p, 64)
        self.press(p, other)
        self.assertNotEqual(p.b.eval("ctx.spectating_over_peer_id"), earlier)

    def test_chat_focus_and_menu_release_and_require_a_fresh_edge(self):
        for closing in ("ctx.is_texting", "ctx.is_paused", "ctx.is_wand_pickup", "menu", "not focused"):
            with self.subTest(closing=closing):
                p = Peers(self.configure)
                first = self.code(p)[0]
                self.press(p, first)
                self.assertTrue(p.b.eval("ctx.coop_emergency_input_block"))
                close = "focused=false" if closing == "not focused" else closing + "=true"
                reopen = "focused=true" if closing == "not focused" else closing + "=false"
                p.b.execute(close)
                self.press(p, first)
                self.assertFalse(p.b.eval("ctx.coop_emergency_input_block"))
                p.b.execute(reopen + f";fixture_held={{[{first}]=true}}")
                p.tick(32)
                self.assertTrue(p.b.eval("ctx.coop_emergency_input_block"))
                self.assertEqual(self.sounds(p.b), 1)  # No direction consumed on reopening.
                p.b.execute("fixture_held=nil")
                p.tick(1)
                self.assertIsNone(p.state(".players.B.pending"))
                self.assertEqual(p.state(".players.B.emergency_lives"), 4)

    def test_direct_keyboard_mouse_and_simulated_pad(self):
        for mode in ("arrows", "letters", "mouse", "pad"):
            with self.subTest(mode=mode):
                p = Peers(self.configure)
                if mode == "pad":
                    p.b.execute("pad_connected=true")
                alias = self.buttons if mode == "pad" else self.letters if mode == "letters" else self.arrows
                code = self.code(p, keys=alias)
                for index, key in enumerate(code):
                    if mode == "mouse":
                        self.press(p, 948021 + index, "fixture_click")
                    elif mode == "pad":
                        self.press(p, key, "fixture_pad")
                    else:
                        self.press(p, key)
                p.tick(12)
                self.assertEqual(self.sounds(p.b), len(code))
                self.assertEqual(p.state(".players.B.emergency_lives"), 2)
                self.assertFalse(p.b.eval("ctx.coop_emergency_input_block"))

    def test_restores_inventory_hp_and_spends_only_once(self):
        p = Peers(self.configure + "settings.mountain_percent=40")
        self.request(p)
        self.assertEqual(p.state(".players.B.emergency_lives"), 4)
        self.wait_for_grant(p)
        self.assertEqual(p.state(".players.B.pending.reason"), "emergency")
        p.tick(12)
        self.assertEqual(p.state(".players.B.emergency_lives"), 2)
        self.assertEqual(p.state(".players.A.emergency_lives"), 4)
        self.assertEqual(p.state(".players.B.run"), 0)
        self.assertEqual(p.b.eval("calls.deserialize"), 1)
        self.assertFalse(p.b.eval("entities[200].alive"))
        self.assertAlmostEqual(p.b.eval("entities[300].c.DamageModelComponent.hp"), 3.2)
        self.assertEqual(p.b.eval("entities[300].c.DamageModelComponent.max_hp"), 8)
        self.assertEqual(p.b.eval("entities[300].c.WalletComponent.money"), 12345)
        self.assertEqual(p.b.eval("entities[300].belongings.wands[2]"), "wand B")
        self.assertEqual(p.b.eval("entities[300].belongings.perks[1]"), "shield")
        self.assertLessEqual(abs(p.b.eval("entities[300].x") - 100), 64)
        p.a.execute("""
            local o=decode(globals.ew_coop_run_v1)
            receive('B','receipt',encode({1,o.serial,true,false,o.emergency_world.run}))
        """)
        p.b.execute("""
            local r=decode(globals.ew_coop_receipt)
            receive('A','restore',encode({'B',{death=r.death,id=r.id,reason='emergency',emergency_run=r.emergency_run}}))
        """)
        p.flush()
        self.assertIsNone(p.state(".players.B.pending"))
        self.assertEqual(p.state(".players.B.emergency_lives"), 2)
        self.assertEqual(p.b.eval("calls.deserialize"), 1)

    def test_host_blocks_unloaded_parallel_and_pending_target_loss(self):
        p = Peers(self.configure)
        p.a.execute("loaded=false")
        self.assertFalse(self.offer(p))
        self.assertIsNone(p.state(".players.B.pending"))
        self.assertEqual(p.state(".players.B.emergency_lives"), 4)
        p.a.execute("loaded=true;entities[100].x=40000")
        p.tick(32)
        self.assertFalse(self.offer(p))
        p.a.execute("entities[100].x=100")
        p.b.execute("loaded=false")
        p.tick(32)
        self.request(p)
        self.assertIsNone(p.state(".players.B.pending"))  # Client has not confirmed landing.
        p.b.execute("ctx.players.A.dc=true")
        p.tick(12)
        self.assertIsNone(p.state(".players.B.pending"))
        self.assertEqual(p.state(".players.B.emergency_lives"), 4)
        self.assertIsNone(p.b.eval("calls.deserialize"))

    def test_waiting_cancel_and_normal_rescue_use_independent_allowances(self):
        p = Peers(self.configure + "settings.seconds=1")
        p.b.execute("loaded=false")
        self.request(p)
        self.assertIsNone(p.state(".players.B.pending"))
        self.press(p, 64)
        p.b.execute("loaded=true")
        self.assertIsNone(p.state(".players.B.pending"))
        p.a.execute("receive('A','statue_complete',encode({'B',1,60}))")
        p.tick(12)
        self.assertEqual(p.state(".players.B.emergency_lives"), 4)
        self.assertEqual(p.state(".players.B.run"), 1)
        self.assertEqual(p.b.eval("calls.deserialize"), 1)

    def test_continue_uses_saved_balances_a_verified_new_world_gets_its_own(self):
        p = Peers(self.configure)
        self.request(p)
        p.tick(12)
        ledger = p.a.eval("globals.ew_coop_run_v1")
        resumed = Peers(self.configure + f"""
            fixture_identity.kind='continue'
            if PEER=='A' then globals.ew_coop_run_v1='{ledger}' end
        """)
        self.assertEqual(resumed.state(".players.A.emergency_lives"), 4)
        self.assertEqual(resumed.state(".players.B.emergency_lives"), 2)
        resumed.a.execute("""
            receive('C','presence',encode({false,false,false,fixture_identity}))
            ctx.players.B.dc=true
        """)
        resumed.tick(2)
        resumed.a.execute("ctx.players.B.dc=false")
        resumed.b.execute("ctx.cap.coop_revival.dead_ready()")
        resumed.flush()
        self.assertEqual(resumed.state(".players.B.emergency_lives"), 2)
        fresh = Peers(self.configure + "fixture_identity.run='3333333333333333'")
        self.assertEqual(fresh.state(".players.A.emergency_lives"), 4)
        self.assertEqual(fresh.state(".players.B.emergency_lives"), 4)


class RevivalTests(unittest.TestCase):
    def test_statue_restores_saved_character_at_body_and_configured_hp_once(self):
        p = Peers("settings.allowance='run'; settings.count=3")
        p.tick(320)
        self.assertEqual(p.b.eval("calls.deserialize"), 1)
        self.assertAlmostEqual(p.b.eval("entities[300].c.DamageModelComponent.hp"), 2.4)
        self.assertEqual(p.b.eval("entities[300].c.DamageModelComponent.max_hp"), 8)
        self.assertEqual(p.b.eval("entities[300].c.WalletComponent.money"), 12345)
        self.assertEqual(p.b.eval("entities[300].belongings.wands[2]"), "wand B")
        self.assertEqual(p.b.eval("entities[300].belongings.spells[1]"), "spark bolt")
        self.assertEqual(p.b.eval("entities[300].belongings.inventory[1]"), "potion")
        self.assertEqual(p.b.eval("entities[300].belongings.perks[1]"), "shield")
        self.assertLess(abs(p.b.eval("entities[300].x") - 100), 65)
        self.assertFalse(p.b.eval("entities[200].alive"))
        self.assertEqual(p.state(".players.B.run"), 1)
        p.a.execute("coop.on_world_update_host()")
        p.b.execute("local r=decode(globals.ew_coop_receipt); receive('A','restore',encode({'B',{death=r.death,id=r.id,reason='statue'}}))")
        p.flush()
        self.assertEqual(p.b.eval("calls.deserialize"), 1)
        self.assertEqual(p.state(".players.B.run"), 1)

    def test_movement_and_invalid_controls_restart_full_channel(self):
        invalid = ["ctx.is_paused", "ctx.is_texting", "ctx.is_inventory_open", "ctx.is_wand_pickup", "menu"]
        for condition in invalid + ["focused"]:
            with self.subTest(condition=condition):
                p = Peers()
                p.tick(200)
                p.a.execute(condition + ("=false" if condition == "focused" else "=true"))
                p.tick(200)
                self.assertIsNone(p.b.eval("calls.deserialize"))
                p.a.execute(condition + ("=true" if condition == "focused" else "=false"))
                p.tick(299)
                self.assertIsNone(p.b.eval("calls.deserialize"))
                p.tick(20)
                self.assertEqual(p.b.eval("calls.deserialize"), 1)
        for action in ["Left", "Right", "Up", "Down", "Jump", "Fly", "Run", "DropItem", "ChangeItemL", "Throw"]:
            with self.subTest(action=action):
                p = Peers()
                p.tick(200)
                p.a.execute(f"entities[100].c.ControlsComponent.mButtonDown{action}=true")
                p.tick(1)
                p.a.execute(f"entities[100].c.ControlsComponent.mButtonDown{action}=false")
                p.tick(299)
                self.assertIsNone(p.b.eval("calls.deserialize"))
                p.tick(20)
                self.assertEqual(p.b.eval("calls.deserialize"), 1)

    def test_item_switch_drop_dead_carrier_and_disabled_controls_cancel(self):
        for change in ["entities[100].c.Inventory2Component.mActiveItem=0", "entities[200].parent=nil",
                       "ctx.players.A.status.is_alive=false", "entities[100].c.ControlsComponent.enabled=false"]:
            with self.subTest(change=change):
                p = Peers()
                p.tick(220)
                p.a.execute(change)
                p.tick(200)
                self.assertIsNone(p.b.eval("calls.deserialize"))

    def test_displacement_mouse_aim_and_recoil_do_not_cancel(self):
        p = Peers()
        p.tick(200)
        p.a.execute("entities[100].x=125; entities[100].velocity=999; entities[100].c.ControlsComponent.mMouseDelta=100")
        p.tick(120)
        self.assertEqual(p.b.eval("calls.deserialize"), 1)

    def test_unloaded_or_blocked_placement_does_not_spend(self):
        for problem in ["loaded=false", "blocked=true"]:
            p = Peers("settings.allowance='run';settings.count=1")
            p.b.execute(problem)
            p.tick(700)
            self.assertIsNone(p.b.eval("calls.deserialize"))
            self.assertEqual(p.state(".players.B.run"), 0)
            self.assertNotIn("You are down", p.b.eval("calls.ui"))

    def test_mountain_uncollected_statue_arrival_only_and_overlap(self):
        p = Peers("settings.allowance='stage';settings.count=2")
        for lua in p.peers.values():
            lua.execute("entities[200].parent=nil; entities[100].c.Inventory2Component.mActiveItem=0")
        p.a.execute("cross.ew_coop_portal_used(100,100,700)")
        p.tick(30)
        self.assertEqual(p.state(".stage"), 0)
        for lua in p.peers.values():
            lua.execute("entities[100].y=700")
        p.tick(70)
        self.assertEqual(p.b.eval("calls.deserialize"), 1)
        self.assertEqual(p.state(".players.B.stage"), 0)
        self.assertEqual(p.state(".stage"), 1)
        p.a.execute("cross.ew_coop_portal_used(100,100,700)")
        p.tick(70)
        self.assertEqual(p.state(".stage"), 1)
        self.assertEqual(p.b.eval("calls.deserialize"), 1)

    def test_wrong_biome_and_nonplayer_portal_are_ignored(self):
        for setup, ent in [("biome='$biome_coalmine'", 100), ("", 200)]:
            p = Peers("settings.statue=false")
            p.a.execute(setup + "\ncross.ew_coop_portal_used(" + str(ent) + ",100,100)")
            p.tick(320)
            self.assertEqual(p.state(".stage"), 0)
            self.assertIsNone(p.b.eval("calls.deserialize"))

    def test_boss_confirmation_once_and_auto_is_free(self):
        p = Peers("settings.statue=false;settings.allowance='run';settings.count=1")
        p.a.execute("entities[400]={alive=true,x=100,y=100,tags={},c={DamageModelComponent={hp=10}}};cross.ew_coop_boss_defeated(400)")
        p.flush()
        self.assertFalse(p.state(".boss"))
        p.a.execute("entities[400].c.DamageModelComponent.hp=0;cross.ew_coop_boss_defeated(400)")
        p.flush()
        p.tick(80)
        self.assertTrue(p.state(".boss"))
        self.assertEqual(p.b.eval("calls.deserialize"), 1)
        self.assertEqual(p.state(".players.B.run"), 0)
        p.a.execute("cross.ew_coop_boss_defeated(400)")
        p.flush()
        p.tick(80)
        self.assertEqual(p.b.eval("calls.deserialize"), 1)

    def test_simultaneous_statue_and_mountain_one_success_and_charge(self):
        p = Peers("settings.allowance='run';settings.count=1")
        p.tick(300)
        p.a.execute("cross.ew_coop_portal_used(100,100,100)")
        p.tick(80)
        self.assertEqual(p.b.eval("calls.deserialize"), 1)
        self.assertLessEqual(p.state(".players.B.run"), 1)

    def test_disabled_mode_and_host_rules(self):
        p = Peers("settings.enabled=false")
        p.tick(400)
        self.assertFalse(p.a.eval("ctx.cap.coop_revival.enabled()"))
        self.assertTrue(p.a.eval("ctx.cap.coop_revival.legacy()"))
        self.assertIsNone(p.b.eval("calls.deserialize"))
        p = Peers()
        p.b.execute("settings.enabled=false;settings.seconds=1")
        p.tick(100)
        self.assertTrue(p.b.eval("ctx.cap.coop_revival.enabled()"))
        self.assertIsNone(p.b.eval("calls.deserialize"))
        p = Peers("ctx.proxy_opt.game_mode='shared_health'")
        p.tick(1)
        self.assertIn("Local Health / Alternate", p.a.eval("calls.ui"))

    def test_host_can_be_revived_by_client_carrier(self):
        p = Peers("""
        ctx.players.A.entity=200;ctx.players.A.status.is_alive=false
        ctx.players.B.entity=100;ctx.players.B.status.is_alive=true
        ctx.my_player=ctx.players[PEER]
        if PEER=='A' then
            flags.ew_flag_notplayer_active=true;globals.ew_coop_death='1'
            globals.ew_local_player_dead=encode({alive=true,x=0,y=0,name='DEBUG_NAME:player',tags={},
                c={DamageModelComponent={hp=1,max_hp=12},ControlsComponent={enabled=true}},belongings={wands={'host wand'}}})
        else flags.ew_flag_notplayer_active=nil;globals.ew_coop_death='0' end
        """)
        p.tick(400)
        self.assertEqual(p.a.eval("calls.deserialize"), 1)
        self.assertAlmostEqual(p.a.eval("entities[300].c.DamageModelComponent.hp"), 3.6)
        self.assertEqual(p.a.eval("entities[300].belongings.wands[1]"), "host wand")
        self.assertEqual(p.state(".players.A.run"), 1)

    def test_exhausted_statue_allowance_still_allows_free_mountain(self):
        p = Peers("settings.allowance='run';settings.count=1")
        p.tick(320)
        self.assertEqual(p.state(".players.B.run"), 1)
        p.b.execute("ctx.my_player.entity=200;entities[200].alive=true;entities[200].parent=101;"
                    "entities[100].c.Inventory2Component.mActiveItem=200;flags.ew_flag_notplayer_active=true;"
                    "globals.ew_coop_death='2';ctx.cap.coop_revival.dead_ready()")
        p.flush()
        p.a.execute("coop.on_should_send_updates()")
        p.flush()
        p.tick(350)
        self.assertEqual(p.b.eval("calls.deserialize"), 1)
        self.assertEqual(p.a.eval("calls.ui"), "") # exhausted notice has faded; allowance remains authoritative
        p.a.execute("cross.ew_coop_portal_used(100,100,100)")
        p.tick(80)
        self.assertEqual(p.b.eval("calls.deserialize"), 2)
        self.assertEqual(p.state(".players.B.run"), 1)

    def test_saved_pending_receipt_reconciles_after_reload_without_duplicate(self):
        p = Peers("settings.allowance='run';settings.count=2")
        # Stop immediately after the owner restores, before delivering receipts.
        for _ in range(320):
            p.a.execute("tick()")
            p.flush()
            p.b.execute("tick()")
            if p.b.eval("calls.deserialize"):
                break
            p.flush()
        self.assertEqual(p.b.eval("calls.deserialize"), 1)
        host_save = p.a.eval("globals.ew_coop_run_v1")
        receipt = p.b.eval("globals.ew_coop_receipt")
        restored = p.b.eval("encode(entities[300])")
        config = f"globals.ew_coop_run_v1='{host_save}';settings.count=99;settings.seconds=1;" + (
            f"if PEER=='B' then globals.ew_coop_receipt='{receipt}';entities[300]=decode('{restored}');"
            "ctx.my_player.entity=300;flags.ew_flag_notplayer_active=nil;entities[200].alive=false end")
        q = Peers(config)
        self.assertEqual(q.state(".players.B.run"), 1)
        self.assertEqual(q.state(".rules.count"), 2)
        self.assertEqual(q.state(".rules.seconds"), 5)
        q.tick(180)
        self.assertIsNone(q.b.eval("calls.deserialize"))
        self.assertEqual(q.state(".players.B.run"), 1)
        # Replaying the old grant re-sends the persisted receipt only.
        q.b.execute("local r=decode(globals.ew_coop_receipt);receive('A','restore',encode({'B',{death=r.death,id=r.id}}))")
        q.flush()
        self.assertIsNone(q.b.eval("calls.deserialize"))

    def test_arrival_event_waits_for_host_replica_position(self):
        p = Peers("settings.statue=false")
        p.a.execute("receive('B','mountain_arrived',encode({100,700,0}))")
        p.tick(20)
        self.assertEqual(p.state(".stage"), 0)
        p.a.execute("entities[200].tags.heart_statue=nil;entities[200].parent=nil;"
                    "entities[200].x=100;entities[200].y=700;ctx.players.B.status.is_alive=true")
        p.tick(1)
        self.assertEqual(p.state(".stage"), 1)

    def test_real_appended_callbacks_filter_other_portals_and_preserve_boss_flag(self):
        p = Peers("settings.statue=false")
        p.a.execute("assert(loadstring(READ('mods/quant.ew/files/system/coop_revival/portal_used.lua')))();updated=100;"
                    "entities[100].filename='data/entities/buildings/teleport_bunker.xml';portal_teleport_used(100,0,0,100,100)")
        p.tick(2)
        self.assertEqual(p.state(".stage"), 0)
        p.a.execute("entities[100].filename='data/entities/buildings/teleport.xml';portal_teleport_used(100,0,0,100,100)")
        p.tick(2)
        self.assertEqual(p.state(".stage"), 1)
        p.a.execute("AddFlagPersistent=function(f) calls.original_flag=f end;StatsLogPlayerKill=function() end;"
                    "entities[400]={alive=true,x=100,y=100,tags={},c={DamageModelComponent={hp=0}}};"
                    "updated=400;boss_first_execution=true;"
                    "assert(loadstring(virtual_files['data/entities/animals/boss_centipede/boss_centipede_update.lua']))()")
        p.flush()
        self.assertEqual(p.a.eval("calls.original_flag"), "boss_centipede")
        self.assertTrue(p.state(".boss"))

    def test_bounded_search_uses_saved_collision_box(self):
        p = Peers()
        p.b.execute("globals.ew_coop_body_box=encode({-10,-20,10,8});"
                    "obstacle=function(x1,y,x2) return x1<115 end")
        p.tick(320)
        self.assertEqual(p.b.eval("calls.deserialize"), 1)
        self.assertGreaterEqual(p.b.eval("entities[300].x"), 126)
        self.assertLessEqual(p.b.eval("entities[300].x"), 164)


class HudTests(unittest.TestCase):
    def test_local_runtime_opacity_and_non_overlapping_decoration(self):
        p = Peers("settings.statue=false")
        p.tick(60)
        original = [(v.x, v.y, v.width, v.height) for v in p.a.globals().calls.images.values()]
        for value in [0, 25, 75, 100]:
            p.a.execute(f'settings.panel_opacity={value}')
            p.b.execute('settings.panel_opacity=100')
            p.tick(1)
            images = list(p.a.globals().calls.images.values())
            decoration = [v for v in images if v.id <= 5]
            self.assertEqual(len(decoration), 0 if value == 0 else 5)
            for i, rect in enumerate(decoration):
                self.assertEqual(rect.alpha, value / 100)
                for other in decoration[i+1:]:
                    intersects = (rect.x < other.x + other.width and other.x < rect.x + rect.width
                                  and rect.y < other.y + other.height and other.y < rect.y + rect.height)
                    self.assertFalse(intersects, 'border/fill alpha must not stack')
            self.assertTrue(all(v.alpha == 1 for v in images if v.id >= 6))
            self.assertIn('Statue revival disabled', p.a.eval('calls.ui'))
            self.assertEqual(p.b.eval("dofile_once('mods/quant.ew/files/system/coop_revival/hud.lua').opacity()"), 1)
            if value:
                self.assertEqual([(v.x, v.y, v.width, v.height) for v in images[:5]], original[:5])
            self.assertIsNone(p.state('.rules.panel_opacity'))
        p.a.execute('settings.panel_opacity=nil')
        self.assertEqual(p.a.eval("dofile_once('mods/quant.ew/files/system/coop_revival/hud.lua').opacity()"), 0.75)
        p.a.execute('settings.panel_opacity=-20')
        self.assertEqual(p.a.eval("dofile_once('mods/quant.ew/files/system/coop_revival/hud.lua').opacity()"), 0)
        p.a.execute('settings.panel_opacity=150')
        self.assertEqual(p.a.eval("dofile_once('mods/quant.ew/files/system/coop_revival/hud.lua').opacity()"), 1)
        p.a.execute('ctx.is_paused=true')
        p.tick(1)
        self.assertEqual(p.a.eval('#calls.images'), 0)

    def test_layout_bounds_long_names_and_tiny_viewports(self):
        p = Peers()
        p.a.execute("hud=dofile_once('mods/quant.ew/files/system/coop_revival/hud.lua')")
        for width, height in [(427, 240), (640, 360), (320, 180), (256, 192), (160, 120)]:
            for title in ['Reviving Bob...', 'Reviving ' + 'W' * 1000, 'Reviving ' + '友' * 300,
                          'Statue revives exhausted', 'No clear place to revive', 'You are down', 'Revival unavailable']:
                status = p.a.table_from(dict(title=title, body='A new Holy Mountain can still revive them. ' + 'longword' * 100,
                                            footer='Revives remaining: Unlimited', progress=0.5))
                box = p.a.globals().hud.layout(1, status, width, height)
                if width < 240:
                    self.assertIsNone(box)
                    continue
                self.assertGreaterEqual(box.x, 8)
                self.assertGreaterEqual(box.y, 60)
                self.assertLessEqual(box.x + box.width, width - 8)
                self.assertLessEqual(box.y + box.height, min(120, height - 24))
                self.assertLessEqual(len(box.lines), 4)
                for line in box.lines.values():
                    self.assertLessEqual(p.a.globals().GuiGetTextDimensions(1, line)[0], box.text_width)
                    line.encode('utf-8')  # malformed/truncated code points would fail decoding above
                self.assertIn('Unlimited', box.lines[len(box.lines)])
        p.a.execute('font_height=12')
        box = p.a.globals().hud.layout(1, p.a.table_from(dict(title='Reviving Bob...', body='Hold still (2.5 / 5s)',
                                      footer='Revives remaining: 2', progress=0.5)), 427, 240)
        self.assertEqual(len(box.lines), 3)
        self.assertIn('Hold still', box.lines[2])
        self.assertLessEqual(box.y + box.height, 120)

    def test_idle_clear_and_menu_hiding_do_not_bypass_channel_cancellation(self):
        p = Peers()
        p.a.execute('entities[100].c.Inventory2Component.mActiveItem=0')
        p.tick(2)
        self.assertEqual(p.a.eval('calls.ui'), '')
        self.assertEqual(p.a.eval('#calls.images'), 0)
        for condition in ['ctx.is_paused', 'ctx.is_inventory_open', 'ctx.is_wand_pickup', 'ctx.is_texting', 'menu']:
            with self.subTest(condition=condition):
                p = Peers()
                p.tick(120)
                self.assertEqual(p.a.eval('calls.ui'), '')
                self.assertIsNotNone(p.a.eval('ctx.cap.coop_revival.presentation().channel'))
                self.assertEqual(p.a.eval('#calls.images'), 0) # no timer panel
                p.a.execute(condition + '=true')
                p.tick(1)
                self.assertEqual(p.a.eval('calls.ui'), '')
                self.assertEqual(p.a.eval('#calls.images'), 0)
                p.a.execute(condition + '=false')
                p.tick(299)
                self.assertIsNone(p.b.eval('calls.deserialize'))
                p.tick(20)
                self.assertEqual(p.b.eval('calls.deserialize'), 1)
                p.a.execute('entities[100].c.Inventory2Component.mActiveItem=0')
                p.tick(1)
                self.assertEqual(p.a.eval('#calls.images'), 0)

    def test_contextual_states_and_hidden_automatic_recovery(self):
        p = Peers('settings.statue=false')
        p.tick(1)
        self.assertIn('Statue revival disabled', p.a.eval('calls.ui'))
        self.assertNotIn('You are down', p.b.eval('calls.ui'))
        p.a.execute('cross.ew_coop_portal_used(100,100,100)')
        p.b.execute('ctx.is_paused=true')
        p.tick(90)
        self.assertEqual(p.b.eval('calls.deserialize'), 1)
        self.assertEqual(p.b.eval('#calls.images'), 0)
        p = Peers()
        p.a.execute('entities[100].c.ControlsComponent.mButtonDownLeft=true')
        p.tick(1)
        self.assertEqual(p.a.eval('calls.ui'), '')
        p.a.execute('entities[100].c.ControlsComponent.mButtonDownLeft=false')
        p.b.execute('blocked=true')
        p.tick(310)
        self.assertIn('Waiting for clear space', p.a.eval('calls.ui'))
        self.assertIn('No clear place to revive', p.b.eval('calls.ui'))


class CameraRegressionTests(unittest.TestCase):
    def test_success_returns_to_player_camera_without_global_free_mode(self):
        p = Peers()
        p.b.execute("local saved=decode(globals.ew_local_player_dead);"
                    "saved.c.PlatformShooterPlayerComponent.center_camera_on_this_entity=false;"
                    "globals.ew_local_player_dead=encode(saved)")
        p.tick(320)
        self.assertEqual(p.b.eval("calls.deserialize"), 1)
        self.assertFalse(p.b.eval("calls.camera_free"))
        p.b.execute("entities[300].x=450;entities[300].y=200")
        p.tick(1)
        self.assertEqual(p.b.eval("calls.camera[1]"), 450)
        self.assertEqual(p.b.eval("calls.camera[2]"), 200)

    def test_expired_and_invalid_grants_return_to_spectator_camera(self):
        for invalid in [False, True]:
            with self.subTest(invalid=invalid):
                p = Peers()
                p.b.execute("blocked=true")
                p.tick(310)
                self.assertEqual(p.b.eval("calls.camera[1]"), 100)
                self.assertFalse(p.b.eval("calls.camera_free"))
                if invalid:
                    p.b.execute("entities[200].parent=nil")
                    p.tick(5)
                else:
                    p.tick(300)
                self.assertIsNone(p.b.eval("calls.deserialize"))
                self.assertFalse(p.b.eval("calls.camera_free"))
                self.assertEqual(p.b.eval("calls.camera[1]"), 900)
                self.assertEqual(p.b.eval("calls.camera[2]"), 900)

    def test_remote_uncollected_statue_streams_destination_through_camera_component(self):
        p = Peers("settings.statue=false")
        p.b.execute("entities[200].parent=nil;DoesWorldExistAt=function() return math.abs(calls.camera[2]-700)<64 end")
        for lua in p.peers.values():
            lua.execute("entities[100].y=700")
        p.a.execute("cross.ew_coop_portal_used(100,100,700)")
        p.tick(90)
        self.assertEqual(p.b.eval("calls.deserialize"), 1)
        self.assertFalse(p.b.eval("calls.camera_free"))
        self.assertEqual(p.b.eval("calls.camera[2]"), p.b.eval("entities[300].y"))

    def test_placement_error_releases_request_and_teardown_does_not_leak_it(self):
        p = Peers()
        p.b.execute("blocked=true")
        p.tick(310)
        p.b.execute("RaytraceSurfacesAndLiquiform=function() error('placement probe') end")
        with self.assertRaisesRegex(LuaError, "placement probe"):
            p.tick(2)
        p.flush()
        p.b.execute("RaytraceSurfacesAndLiquiform=function() return true end")
        p.tick(3)
        self.assertFalse(p.b.eval("calls.camera_free"))
        self.assertEqual(p.b.eval("calls.camera[1]"), 900)
        p.b.execute("spectate.request_camera_position(1,2);ctx.run_ended=true")
        p.tick(1)
        p.b.execute("ctx.run_ended=false")
        p.tick(1)
        self.assertEqual(p.b.eval("calls.camera[1]"), 900)


class BossHookRegressionTests(unittest.TestCase):
    def boss(self):
        p = Peers("settings.statue=false")
        p.a.execute("""
        events={}; notifications=0; flag_calls=0; stats_calls=0; portal_calls=0
        AddFlagPersistent=function(f) assert(f=='boss_centipede');flag_calls=flag_calls+1;events[#events+1]='flag' end
        original_flag=AddFlagPersistent
        StatsLogPlayerKill=function() stats_calls=stats_calls+1;events[#events+1]='stats' end
        local old_cross=CrossCall
        CrossCall=function(name,...)
            if name=='ew_coop_boss_defeated' then notifications=notifications+1;events[#events+1]='notify';notified_after_append=append_ran end
            return old_cross(name,...)
        end
        EntityLoad=function(file) if file:find('teleport_ending_victory_delay',1,true) then portal_calls=portal_calls+1 end;return 401 end
        entities[400]={alive=true,x=100,y=100,tags={},c={DamageModelComponent={hp=10,max_hp=100}}}
        updated=400
        boss_source=virtual_files['data/entities/animals/boss_centipede/boss_centipede_update.lua']
        """)
        return p

    def test_1000_re_evaluations_do_not_wrap_flag_or_accumulate_callbacks(self):
        p = self.boss()
        p.a.execute("""
        for i=1,1000 do
            local transform=assert(loadstring(READ('mods/quant.ew/files/system/coop_revival/boss_confirmed.lua')))()
            assert(transform(boss_source)==boss_source)
            assert(loadstring(boss_source))()
        end
        assert(AddFlagPersistent==original_flag and notifications==0 and flag_calls==0)
        entities[400].c.DamageModelComponent.hp=0;check_death()
        assert(notifications==1 and flag_calls==1 and stats_calls==1 and portal_calls==1)
        for i=1,1000 do assert(loadstring(boss_source))();check_death() end
        assert(notifications==1 and AddFlagPersistent==original_flag)
        """)
        p.flush()
        self.assertTrue(p.state(".boss"))

    def test_first_execution_death_precedes_any_append_and_preserves_normal_effects(self):
        p = self.boss()
        p.a.execute(r"""
        entities[400].c.DamageModelComponent.hp=0;boss_first_execution=true
        assert(loadstring(boss_source .. '\nappend_ran=true'))()
        assert(not notified_after_append)
        assert(flag_calls==1 and notifications==1 and stats_calls==1 and portal_calls==1)
        assert(events[1]=='flag' and events[2]=='notify' and events[3]=='stats')
        assert(entities[400].c.DamageModelComponent.kill_now and globals.FINAL_BOSS_ACTIVE=='0')
        """)
        p.flush()
        self.assertTrue(p.state(".boss"))

    def test_live_boss_sampo_arena_exit_unload_and_non_owner_do_not_announce(self):
        p = self.boss()
        p.a.execute("""
        assert(loadstring(boss_source))();check_death()
        flags.ew_sampo_picked=true;globals.FINAL_BOSS_ACTIVE='1';entities[400].x=50000;check_death()
        entities[400].c.DamageModelComponent=nil;check_death()
        assert(notifications==0 and flag_calls==0)
        entities[400].c.DamageModelComponent={hp=0,max_hp=100};entities[400].owned=false
        check_death()
        assert(not EntityHasTag(400,'ew_coop_kolmi_defeat_reported'))
        """)
        self.assertFalse(any(method == "boss_defeated" for _, method, _ in p.q))
        p.flush()
        self.assertFalse(p.state(".boss"))
        # A later actual owner may announce; the non-owner did not mark the entity.
        p.a.execute("entities[400].owned=true;assert(loadstring(boss_source))();check_death()")
        p.flush()
        self.assertTrue(p.state(".boss"))

    def test_real_vanilla_death_body_and_component_execution_order(self):
        path = pathlib.Path(os.environ.get("NOITA_DATA_WAK", r"D:\SteamLibrary\steamapps\common\Noita\data\data.wak"))
        if not path.exists():
            self.skipTest("Set NOITA_DATA_WAK to additionally exercise installed vanilla boss source")
        import xml.etree.ElementTree as ET
        data, pos, sources = path.read_bytes(), 16, {}
        for _ in range(struct.unpack_from('<I', data, 4)[0]):
            off, size, length = struct.unpack_from('<III', data, pos)
            pos += 12
            name = data[pos:pos+length].decode()
            pos += length
            if name in ['data/entities/animals/boss_centipede/boss_centipede_update.lua',
                        'data/entities/animals/boss_centipede/boss_centipede.xml']:
                sources[name] = data[off:off+size].decode()
        # Noita accepts decorative XML comments containing repeated hyphens,
        # which strict XML parsers reject. Parse just the real Lua components.
        components = [ET.fromstring(c) for c in re.findall(r'<LuaComponent\b.*?</LuaComponent>',
                      sources['data/entities/animals/boss_centipede/boss_centipede.xml'], re.S)]
        component = next(c for c in components if c.get('script_source_file', '').endswith('boss_centipede_update.lua'))
        self.assertEqual(component.get('execute_every_n_frame'), '-1')
        self.assertEqual(component.get('execute_times').strip(), '1')
        self.assertEqual(component.get('vm_type'), 'ONE_PER_COMPONENT_INSTANCE')
        self.assertEqual(component.get('enable_coroutines'), '1')
        raw = sources['data/entities/animals/boss_centipede/boss_centipede_update.lua']
        body = 'function check_death()' + raw.split('function check_death()', 1)[1].split('-- Basic idle function', 1)[0]
        p = self.boss()
        p.a.globals().VANILLA_DEATH = body
        p.a.execute(r"""
        local transform=dofile_once('mods/quant.ew/files/system/coop_revival/boss_confirmed.lua')
        boss_source=transform('local is_dead=false;local is_aggro=true;local death_sound_started=false\n' .. VANILLA_DEATH .. '\ncheck_death()')
        SetRandomSeed=function() end; ComponentGetValueFloat=ComponentGetValue2
        move_to_reference=function() end;GameTriggerMusicFadeOutAndDequeueAll=function() end
        GameEntityPlaySound=function() end;PhysicsApplyForce=function() end;PhysicsApplyTorque=function() end
        GameScreenshake=function() end;GameCreateParticle=function() end;Random=function() return 0 end
        EntityGetWithTag=function() return {} end;ComponentSetValue=ComponentSetValue2
        print=function() end
        entities[400].c.DamageModelComponent.hp=0
        assert(loadstring(boss_source .. '\nappend_ran=true'))()
        assert(notifications==1 and flag_calls==1 and stats_calls==1 and portal_calls==1 and not notified_after_append)
        for i=1,1000 do assert(loadstring(boss_source))() end
        assert(notifications==1 and AddFlagPersistent==original_flag)
        """)
        p.flush()
        self.assertTrue(p.state(".boss"))


class ShopSourceInspectionTests(unittest.TestCase):
    def test_installed_vanilla_shop_places_scenes_only_with_spell_rows(self):
        path = pathlib.Path(os.environ.get("NOITA_DATA_WAK", r"D:\SteamLibrary\steamapps\common\Noita\data\data.wak"))
        if not path.exists():
            self.skipTest("Set NOITA_DATA_WAK to exercise installed vanilla shop generation source")
        data, pos, source = path.read_bytes(), 16, None
        for _ in range(struct.unpack_from('<I', data, 4)[0]):
            off, size, length = struct.unpack_from('<III', data, pos)
            pos += 12
            name = data[pos:pos+length].decode()
            pos += length
            if name == 'data/scripts/biomes/temple_altar.lua':
                source = data[off:off+size].decode()
                break
        self.assertIsNotNone(source)
        lua = LuaRuntime()
        lua.execute('''
        dofile=function() end;dofile_once=dofile;RegisterSpawnFunction=function() end
        temple_random=function() return '1','1' end
        EntityLoad=function() end;SetRandomSeed=function() end
        GlobalsGetValue=function(_,default) return default end
        branch=0;Random=function(lo,hi) if lo==0 then return branch else return 1 end end
        scenes={};items={};wands={}
        generate_shop_item=function(...) items[#items+1]={...} end
        generate_shop_wand=function(...) wands[#wands+1]={...} end
        LoadPixelScene=function(...) scenes[#scenes+1]={...} end
        ''')
        lua.execute(source)
        lua.execute('''
        spawn_all_shopitems(-331,1395)
        assert(#items==10 and #scenes==5 and #wands==0)
        for i,s in ipairs(scenes) do
            assert(s[1]=='data/biome_impl/temple/shop_second_row.png')
            assert(math.abs(s[3]-(-331+(i-1)*132/5-8))<0.000001 and s[4]==1373)
            assert(s[5]=='' and s[6]==true)
            assert(items[2*i][2]==1365)
        end
        scenes={};items={};wands={};branch=100
        spawn_all_shopitems(-331,2931)
        assert(#items==0 and #scenes==0 and #wands==5)
        ''')


class RuleTests(unittest.TestCase):
    def setUp(self):
        self.lua = LuaRuntime(unpack_returned_tuples=True)
        self.lua.globals().READ = lambda path: (ROOT / path.removeprefix("mods/")).read_text(encoding="utf8")
        self.lua.execute("function dofile_once(path) return assert(loadstring(READ(path)))() end")
        self.lua.execute("R=" + "assert(loadstring(...))()", (ROOT / "quant.ew/files/system/coop_revival/rules.lua").read_text())

    def test_limits_reset_deduplication_and_boss_options(self):
        self.lua.execute("""
        local r=R.settings(function(k) if k=='enabled' then return true elseif k=='allowance' then return 'stage' elseif k=='count' then return 2 end end)
        local s=R.new(r); local p=R.player(s,'B'); p.death=1
        assert(R.reserve(s,'B',1,'statue',0,0)); assert(not R.reserve(s,'B',1,'mountain',0,0))
        assert(not R.finish(s,'B',1,999,true)); assert(R.finish(s,'B',1,1,true)); assert(not R.finish(s,'B',1,1,true))
        p.death=2; assert(R.reserve(s,'B',2,'statue',0,0)); assert(R.finish(s,'B',2,2,true))
        assert(R.remaining(s,'B')==0); p.death=3; assert(not R.reserve(s,'B',3,'statue',0,0))
        assert(R.reserve(s,'B',3,'mountain',0,0)); assert(R.finish(s,'B',3,3,true)); assert(p.stage==2)
        assert(R.checkpoint(s,'0:4')); assert(p.stage==0); p.stage=1
        assert(not R.checkpoint(s,'0:4')); assert(p.stage==1)
        r.allowance='run'; assert(R.remaining(s,'B')==0); assert(R.checkpoint(s,'0:6')); assert(p.run==2)
        assert(R.boss_defeated(s)); assert(not R.boss_defeated(s)); assert(R.remaining(s,'B')==math.huge)
        r.boss_unlimited=false; assert(R.remaining(s,'B')==0)
        """)

    def test_numeric_validation_and_clock_gaps(self):
        self.lua.execute("""
        local r=R.settings(function(k) if k=='seconds' then return 0/0 elseif k=='count' then return -10 end end)
        assert(r.seconds==5 and r.count==1 and r.allowance=='unlimited')
        r=R.settings(function(k) if k=='seconds' then return 900 elseif k=='count' then return '2.9' end end)
        assert(r.seconds==120 and r.count==2)
        local c=R.channel(nil,'B',1,1,0,true); c=R.channel(c,'B',1,2,1/60,true); assert(c.ticks==1)
        c=R.channel(c,'B',1,3,5,true); assert(c.ticks==0)
        c=R.channel(c,'B',1,50,5.01,true); assert(c.ticks==0)
        assert(not R.channel(c,'B',1,51,5.02,false))
        """)

    def test_pending_failure_is_free_and_stage_boss_history_roundtrips(self):
        self.lua.execute("""
        local r=R.settings(function(k) if k=='allowance' then return 'run' end end)
        local s=R.new(r);local p=R.player(s,'B');p.death=1
        assert(R.reserve(s,'B',1,'statue',0,0));assert(R.finish(s,'B',1,1,false));assert(p.run==0)
        assert(R.reserve(s,'B',1,'statue',0,0));assert(not R.finish(s,'B',1,1,false));assert(p.pending)
        assert(R.finish(s,'B',1,2,true));assert(p.run==1);assert(R.checkpoint(s,'0:2'));assert(R.boss_defeated(s))
        saved=s
        """)
        self.lua.globals().READ = lambda p: (ROOT / p.removeprefix("mods/")).read_text(encoding="utf-8")
        self.lua.execute("""
        local b=assert(loadstring(READ('mods/quant.ew/files/lib/bitser.lua')))()
        local base=assert(loadstring(READ('mods/quant.ew/files/resource/base64.lua')))()
        local copy=b.loads(base.decode(base.encode(b.dumps(saved))))
        assert(copy.boss and copy.stage==1 and copy.players.B.run==1)
        assert(not R.checkpoint(copy,'0:2'))
        assert(R.new(copy.rules).players.B==nil) -- genuinely new run starts fresh
        """)


if __name__ == "__main__":
    unittest.main(verbosity=2)
