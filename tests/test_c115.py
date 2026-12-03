"""Focused checks for C115 using the existing simulated two-peer Noita fixture."""

import os
from pathlib import Path
import struct
import unittest

import test_coop_revival as protocols
from test_coop_revival import Peers


OPT_IN = """
    fixture_legacy_er = true
    settings.emergency_lives = true
    local run = {kind='new', run='1111111111111111', rules='2222222222222222'}
    ctx.cap.run_session = { verified_identity = function() return run end }
    if PEER == 'B' then
        ctx.my_player.status.is_alive = true
        flags.ew_flag_notplayer_active = nil
        entities[200].tags = {}
        entities[200].c.DamageModelComponent = {hp=8, max_hp=8}
    end
"""
PICKUP = """
    function make_heart(item, path, origin)
        entities[item] = {alive=true, x=50, y=60, filename=path, tags={}, c={
            ItemComponent = {},
            VariableStorageComponent = {name='ew_emergency_heart_origin_v2', value_string=origin}
        }}
    end
    -- Substitute only the engine's health/removal, not the production observer.
    item_pickup = function(item, actor)
        local d = entities[actor].c.DamageModelComponent
        d.max_hp = d.max_hp + (entities[item].filename:find('better') and 2 or 1)
        EntityKill(item)
    end
    assert(loadstring(READ('mods/quant.ew/files/system/coop_revival/heart_picked_up.lua')))()
"""


class Credits(unittest.TestCase):
    def test_stock_shared_health_callback_still_mirrors_without_charge_credits(self):
        p = Peers(OPT_IN + "ctx.proxy_opt.game_mode='shared_health'")
        shared = """
            shared_max, shared_hp = 8,5
            ctx.cap.health = {
                health=function() return shared_hp end, max_health=function() return shared_max end,
                set_health=function(v) shared_hp=v end, set_max_health=function(v) shared_max=v end,
            }
            function GameTriggerMusicCue() end
            shared_heart=dofile_once('mods/quant.ew/files/system/heart_pickups/heart_pickups.lua')
            assert(loadstring(READ('mods/quant.ew/files/system/heart_pickups/append/heart.lua')))()
        """
        for lua in (p.a, p.b):
            lua.execute(PICKUP + shared)
        p.b.execute("""
            make_heart(501, 'data/entities/items/pickup/heart.xml', 'C:73692170417:1')
            item_pickup(501, ctx.my_player.entity, '')
            shared_heart.on_world_update()
        """)
        p.flush()
        self.assertEqual((p.a.eval("shared_max"), p.b.eval("shared_max")), (9, 9))
        self.assertFalse(p.state(".rules.emergency_lives"))
        self.assertIsNone(p.state(".emergency_world"))

    def test_native_callback_scopes_collector_while_duplicate_item_keeps_stock_effect(self):
        p = Peers(OPT_IN)
        p.a.execute(PICKUP)
        p.b.execute(PICKUP)
        p.a.execute("""
            make_heart(501, 'data/entities/items/pickup/heart.xml', 'C:173692170417:1')
            item_pickup(501, ctx.my_player.entity, '')
        """)
        p.tick(1)
        self.assertEqual(p.state(".players.A.emergency_lives"), 6)
        self.assertEqual(p.state(".players.B.emergency_lives"), 4)
        self.assertEqual(p.a.eval("entities[100].c.DamageModelComponent.max_hp"), 9)
        p.b.execute("""
            -- Another local representation of the same canonical chest slot.
            make_heart(501, 'data/entities/items/pickup/heart.xml', 'C:173692170417:1')
            item_pickup(501, ctx.my_player.entity, '')
            make_heart(502, 'data/entities/items/pickup/heart_better.xml', 'C:173692170417:2')
            item_pickup(502, ctx.my_player.entity, '')
        """)
        p.tick(1)
        self.assertEqual(p.state(".players.A.emergency_lives"), 6)
        self.assertEqual(p.state(".players.B.emergency_lives"), 6)
        self.assertEqual(p.b.eval("entities[200].c.DamageModelComponent.max_hp"), 11)
        self.assertEqual(p.state(".emergency_claims['C:173692170417:1']"), "A")
        self.assertEqual(p.state(".emergency_claims['C:173692170417:2']"), "B")
        self.assertFalse(p.b.eval("next(decode(globals.ew_coop_emergency_pickups_v3).items) ~= nil"))

    def test_fresh_early_guest_pickup_precedes_first_host_snapshot(self):
        def early_pickup(p):
            p.b.execute(PICKUP + """
                make_heart(505, 'data/entities/items/pickup/heart.xml', 'C:173692170417:3')
                item_pickup(505, ctx.my_player.entity, '')
                for _=1,6 do tick() end
                assert(entities[200].c.DamageModelComponent.max_hp == 9 and not EntityGetIsAlive(505))
                assert(globals.ew_coop_emergency_pickups_v3 == nil)
            """)

        p = Peers(OPT_IN, before_first_snapshot=early_pickup)
        self.assertEqual(p.state(".players.A.emergency_lives"), 4)
        self.assertEqual(p.state(".players.B.emergency_lives"), 4)
        p.tick(2)
        self.assertEqual(p.state(".players.A.emergency_lives"), 4)
        self.assertEqual(p.state(".players.B.emergency_lives"), 6)
        self.assertEqual(p.state(".emergency_claims['C:173692170417:3']"), "B")
        self.assertIsNone(p.b.eval("next(decode(globals.ew_coop_emergency_pickups_v3).items)"))

    def test_non_pickup_and_excluded_paths_leave_balance_alone(self):
        p = Peers(OPT_IN)
        p.a.execute(PICKUP + """
            local prefix = 'data/entities/items/pickup/'
            for i, file in ipairs({'heart_fullhp.xml', 'heart_fullhp_temple.xml', 'heart_evil.xml'}) do
                make_heart(i+501, prefix .. file, 'C:12345:' .. i)
                item_pickup(i+501, ctx.my_player.entity, '')
            end
            make_heart(600, prefix .. 'heart.xml', '77:88')
            item_pickup(600, ctx.my_player.entity, '')
            make_heart(601, prefix .. 'heart.xml', 'G:23445')
            assert(CrossCall('ew_emergency_heart_before', 601, 100))
            CrossCall('ew_emergency_heart_after', 601, 100)
            -- The callback returned but the item was not consumed.
            make_heart(602, prefix .. 'heart.xml', 'G:23446')
            assert(not CrossCall('ew_emergency_heart_before', 602, 200))
        """)
        p.tick(5)
        self.assertEqual(p.state(".players.A.emergency_lives"), 4)
        self.assertEqual(p.state(".players.B.emergency_lives"), 4)
        self.assertFalse(p.a.eval("next(decode(globals.ew_coop_run_v1).emergency_claims) ~= nil"))

    def test_cap_is_terminal_and_confirmed_price_debits_once(self):
        p = Peers(OPT_IN)
        p.a.execute("""
            local rules = dofile_once('mods/quant.ew/files/system/coop_revival/rules.lua')
            local state = decode(globals.ew_coop_run_v1)
            assert(state.emergency_world.version == 3)
            for n=1,4 do assert(rules.credit_emergency_heart(state, 'A', 'G:'..n) == 'credited') end
            assert(rules.emergency_balance(state, 'A') == 12)
            assert(rules.credit_emergency_heart(state, 'A', 'G:5') == 'capped')
            state.players.A.death = 1
            local t = rules.reserve(state, 'A', 1, 'emergency', 100, 100, 'B', {request=1, price=3})
            assert(t ~= nil and t.emergency_price == 3 and rules.emergency_balance(state, 'A') == 12)
            assert(rules.finish(state, 'A', 1, t.id, true))
            state = decode(encode(state))
            assert(rules.emergency_balance(state, 'A') == 9)
            assert(not rules.finish(state, 'A', 1, t.id, true))
            assert(rules.credit_emergency_heart(state, 'A', 'G:5') == 'duplicate')
            assert(rules.emergency_balance(state, 'A') == 9)
            assert(rules.emergency_balance(state, 'B') == 4)
        """)

    def test_legacy_ledgers_are_refused_without_reinterpreting_saved_balances(self):
        p = Peers(OPT_IN)
        p.a.execute("""
            local rules = dofile_once('mods/quant.ew/files/system/coop_revival/rules.lua')
            local old = decode(globals.ew_coop_run_v1)
            old.players.A.emergency_lives = 0
            old.players.B.emergency_lives = 1
            old.players.B.pending = {reason='emergency', emergency_price=2}
            for _, version in ipairs({1, 2, 9, false}) do
                old.emergency_world.version = version or nil
                rules.migrate(old)
                assert(old.emergency_world.version == (version or nil))
                assert(old.players.B.pending.emergency_price == 2)
                assert(old.players.A.emergency_lives == 0 and old.players.B.emergency_lives == 1)
                assert(not rules.emergency_capacity(old) and not rules.emergency_balance(old, 'B'))
                assert(not rules.credit_emergency_heart(old, 'A', 'G:12'))
                assert(not rules.emergency_price_allowed(old, 3))
            end
        """)


THREATS = """
    function enemy(id, file, hp, x, y, prey, noticed)
        entities[id] = {alive=true, filename=file, x=x, y=y, tags={enemy=true}, c={
            GenomeDataComponent = {},
            DamageModelComponent = {hp=hp,max_hp=hp},
            AnimalAIComponent = {mGreatestPrey=prey,mFramesWithoutTarget=0,mHasNoticedPlayer=noticed},
        }}
    end
    function EntityGetInRadiusWithTag(x,y,r,tag)
        local result = {}
        for id,e in pairs(entities) do
            if e.tags[tag] and (e.x-x)^2 + (e.y-y)^2 <= r^2 then result[#result+1] = id end
        end
        return result
    end
    danger = dofile_once('mods/quant.ew/files/system/coop_revival/emergency_danger.lua')
    function pressure()
        return danger.sample(ctx.my_player.entity, 112, 100)
    end
"""


class Quotes(unittest.TestCase):
    def prepare(self, prospect=THREATS):
        self.ui = protocols.EmergencyLivesTests()
        p = Peers(self.ui.configure)
        p.a.execute(prospect)
        return p

    def credit(self, p, count):
        for i in range(1, count + 1):
            p.a.execute(f"receive('B','emergency_pickups',encode({{fixture_identity.run,fixture_identity.rules,"
                        f"{{{{'G:{i}','normal'}}}}}}))")
        p.flush()

    def test_bounded_pressure_uses_engagement_distance_cover_authority_and_family(self):
        p = self.prepare()
        p.a.execute("""
            assert(danger.tier(pressure()) == 2)
            for i=501,532 do enemy(i,'data/entities/animals/miniblob.xml',1,132,100,100,true) end
            assert(danger.tier(pressure()) == 2)
            enemy(601,'data/entities/animals/zombie.xml',1,208,100,100,true)
            -- Outside the fixture's view, but engaged and still relevant.
            assert(danger.tier(pressure()) == 3)
            entities[601].c.AnimalAIComponent.mGreatestPrey=99
            entities[601].c.AnimalAIComponent.mHasNoticedPlayer=false
            assert(danger.tier(pressure()) == 2)
            entities[601].owned=false
            assert(danger.tier(pressure()) == 3)
            RaytraceSurfaces=function(x) return x > 140 end
            assert(danger.tier(pressure()) == 2)
            local boss='data/entities/animals/boss_alchemist/boss_alchemist.xml'
            enemy(602,boss,16,245,100,0,false)
            assert(danger.tier(pressure()) == 2)
            enemy(602,boss,16,148,100,100,true)
            assert(danger.tier(pressure()) == 4)
            entities[602].friendly=true
            assert(danger.tier(pressure()) == 2)
            loaded=false
            assert(pressure()==nil)
            assert(danger.smooth(3,1.4) == 3)
            assert(danger.smooth(3,1.4,2) == 2)
            assert(danger.smooth(4,0) == 2)
            assert(danger.smooth(2,1.6) == 2 and danger.smooth(2,1.6,3) == 3)
        """)

    def test_quotes_all_three_prices_and_debits_exact_quarter_units(self):
        scenes = {
            2: "",
            3: "enemy(501,'data/entities/animals/zombie.xml',1,124,100,100,true)",
            4: "enemy(501,'data/entities/animals/boss_alchemist/boss_alchemist.xml',16,124,100,100,true)",
        }
        for price, scene in scenes.items():
            with self.subTest(price=price):
                p = self.prepare()
                p.a.execute(scene)
                self.ui.request(p, price)
                self.ui.wait_for_grant(p)
                self.assertEqual(p.state(".players.B.pending.emergency_price"), price)
                self.assertEqual(p.state(".players.B.emergency_lives"), 4)
                p.tick(12)
                self.assertEqual(p.state(".players.B.emergency_lives"), 4 - price)
                self.assertEqual(p.state(".players.A.emergency_lives"), 4)
                self.assertAlmostEqual(p.b.eval("entities[300].c.DamageModelComponent.hp"), 2.4)
                self.assertEqual(p.b.eval("entities[300].c.DamageModelComponent.max_hp"), 8)

    def test_shortage_captures_nothing(self):
        p = self.prepare()
        self.ui.request(p)
        p.tick(12)
        self.assertEqual(p.state(".players.B.emergency_lives"), 2)
        # A separate copy checks shortage with the previous confirmed balance.
        ledger = p.a.eval("globals.ew_coop_run_v1")
        p = Peers(self.ui.configure + f"""
            fixture_identity.kind='continue'
            if PEER=='A' then globals.ew_coop_run_v1='{ledger}' end
            if PEER=='B' then
                globals.ew_coop_death='2'
                globals.ew_coop_death_location=encode({{death=2,x=80,y=100,ng=0}})
            end
        """)
        p.a.execute(THREATS + "enemy(501,'data/entities/animals/zombie.xml',1,124,100,100,true)")
        code = self.ui.code(p, 3)
        self.ui.press(p, code[0])
        self.assertEqual(self.ui.sounds(p.b), 0)
        self.assertFalse(p.b.eval("ctx.coop_emergency_input_block"))
        self.assertEqual(p.state(".players.B.emergency_lives"), 2)

    def test_pin_survives_movement_missing_terrain_and_replica_during_entry_and_wait(self):
        p = self.prepare()
        code = self.ui.code(p)
        token = p.quotes["B"]["id"]
        p.a.execute("entities[100].x=225")
        p.b.execute("entities[100].x=225")
        p.tick(40)
        self.assertEqual(p.quotes["B"]["id"], token)
        self.ui.press(p, code[0])
        p.a.execute("blocked=true;entities[100].x=300")
        p.b.execute("ctx.players.A.entity=nil")
        p.tick(100)
        self.assertTrue(p.b.eval("ctx.coop_emergency_input_block"))
        for key in code[1:]:
            self.ui.press(p, key)
        p.tick(35)
        self.assertIsNone(p.state(".players.B.pending"))
        self.assertEqual(p.state(".players.B.emergency_lives"), 4)
        self.assertEqual(self.ui.sounds(p.b), len(code))
        p.a.execute("blocked=false")
        p.b.execute("ctx.players.A.entity=100;entities[100].x=300")
        p.tick(70)
        self.assertEqual(p.state(".players.B.emergency_lives"), 2)
        self.assertEqual(p.b.eval("calls.deserialize"), 1)

    def test_true_loss_and_unsafe_timeout_are_free(self):
        for change, frames in (("ctx.players.A.status.is_alive=false", 12), ("blocked=true", 250)):
            with self.subTest(change=change):
                p = self.prepare()
                code = self.ui.code(p)
                self.ui.press(p, code[0])
                p.a.execute(change)
                for key in code[1:]:
                    self.ui.press(p, key)
                p.tick(frames)
                self.assertFalse(p.b.eval("ctx.coop_emergency_input_block"))
                self.assertIsNone(p.state(".players.B.pending"))
                self.assertEqual(p.state(".players.B.emergency_lives"), 4)
                self.assertIsNone(p.b.eval("calls.deserialize"))

    def test_pressing_visible_code_pins_previous_quote_during_network_race(self):
        p = self.prepare()
        code = self.ui.code(p)
        original = p.quotes["B"]["id"]
        p.a.execute("enemy(501,'data/entities/animals/boss_alchemist/boss_alchemist.xml',16,124,100,100,true)")
        for _ in range(65):
            p.tick(1)
            if p.quotes["B"]["id"] != original:
                break
        self.assertEqual(p.quotes["B"]["tier"], 4)
        for key in code:
            self.ui.press(p, key)
        p.tick(12)
        self.assertEqual(p.state(".players.B.emergency_lives"), 2)
        self.assertEqual(self.ui.sounds(p.b), len(code))

    def test_normal_rescue_wins_before_final_validation(self):
        p = self.prepare()
        for key in self.ui.code(p)[:-1]:
            self.ui.press(p, key)
        p.a.execute("receive('A','statue_complete',encode({'B',1,300}))")
        p.flush()
        p.tick(12)
        self.assertEqual(p.state(".players.B.resolved"), 1)
        self.assertEqual(p.state(".players.B.emergency_lives"), 4)
        self.assertFalse(p.b.eval("ctx.coop_emergency_input_block"))

    def test_saved_confirmation_debits_after_resume_without_receipt_delivery(self):
        p = self.prepare()
        self.credit(p, 2)
        p.a.execute("enemy(501,'data/entities/animals/zombie.xml',1,124,100,100,true)")
        self.ui.request(p, 3)
        self.ui.wait_for_grant(p)
        # Drop the dead player's post-restore network messages just as the engine
        # closes after saving the local restore proof and before the host ACK.
        p.b.globals().SEND = lambda *_: None
        p.tick(12)
        self.assertIsNotNone(p.state(".players.B.pending"))
        host = p.a.eval("globals.ew_coop_run_v1")
        proof = p.b.eval("globals.ew_coop_receipt")
        self.assertTrue(proof)
        resumed = Peers(self.ui.configure + f"""
            fixture_identity.kind = 'continue'
            if PEER == 'A' then globals.ew_coop_run_v1 = '{host}'
            else
                globals.ew_coop_receipt = '{proof}'
                flags.ew_flag_notplayer_active = nil
                ctx.my_player.status.is_alive = true
            end
        """)
        self.assertEqual(resumed.state(".players.B.emergency_lives"), 5)
        self.assertIsNone(resumed.state(".players.B.pending"))
        resumed.b.execute("ctx.cap.coop_revival.dead_ready()")
        resumed.flush()
        self.assertEqual(resumed.state(".players.B.emergency_lives"), 5)
        resumed.a.execute("""
            receive('B','emergency_pickups',encode({fixture_identity.run,fixture_identity.rules,{{'G:1','normal'}}}))
        """)
        self.assertEqual(resumed.state(".players.B.emergency_lives"), 5)

    def test_authentication_and_stale_report_never_supplies_a_calm_quote(self):
        p = self.prepare()
        p.a.globals().SEND = lambda *_: None
        # No living owner sample is possible; remote and stale reports cannot invent one.
        p.a.execute("loaded=false")
        p.tick(5)
        p.a.execute("""
            local report={x=100,y=100,sx=112,sy=100,score=0}
            receive('B','emergency_quote_report',encode({'B',fixture_identity.run,fixture_identity.rules,1,1,report,false}))
            receive('A','emergency_quote_report',encode({'B',fixture_identity.run,fixture_identity.rules,1,1,report,false}))
        """)
        p.tick(95)
        self.assertFalse(p.quotes.get("B"))
        self.assertEqual(p.state(".players.B.emergency_lives"), 4)

    def test_longest_pattern_at_narrow_width_and_unambiguous_first_inputs(self):
        p = self.prepare()
        p.b.execute("""
            local base='mods/quant.ew/files/system/coop_revival/'
            local input=dofile_once(base..'emergency_lives.lua')
            local codes=dofile_once(base..'emergency_patterns.lua')
            assert(codes.charges(0)=='0' and codes.charges(1)=='0.25' and codes.charges(3)=='0.75'
                and codes.charges(6)=='1.5' and codes.charges(12)=='3')
            local sizes={}
            for price=2,4 do
                for id=1,4 do
                    local pattern=codes.get(price,id)
                    sizes[price]=sizes[price] or {}
                    sizes[price][#pattern]=true
                end
            end
            assert(sizes[2][4] and sizes[2][6] and sizes[3][5] and sizes[3][8] and sizes[4][7] and sizes[4][10])
            local view={death=1,targets={A='Teammate'},balance=6,offer={target='A',id=10,tier=4,price=4,code=3}}
            local arrows, wasd={82,80,81,79}, {26,4,22,7}
            local pattern=codes.get(4,3)
            screen_w=427;screen_h=240
            local click=GuiImageButton
            local x, y, count = {}, nil, 0
            function GuiImageButton(gui,id,vx,vy,text,path)
                x[id-948020], y=vx, vy
                count=math.max(count,id-948020)
                return click(gui,id,vx,vy,text,path)
            end
            local pins, requests=0,0
            local function draw()
                input.update(view,function() pins=pins+1 end,function() requests=requests+1 end,
                    function() end,function() end)
            end
            draw()
            fixture_keys={[82]=true,[80]=true};draw()
            assert(pins==0 and not input.owns_key(82))
            fixture_keys={[82]=true,[26]=true};draw()
            assert(pins==1 and input.owns_key(82) and not input.owns_key(55))
            fixture_keys=nil
            for i=2,#pattern do
                fixture_key=(i%2==0 and wasd or arrows)[pattern[i]]
                draw()
            end
            fixture_key=nil;draw()
            assert(requests==1 and count==10 and x[10]+22<=427 and x[1]>=0)
            assert(math.abs((x[1]+x[10]+22)/2-427/2)<=1 and math.abs(y+11-240*.63)<=1)
        """)
        self.assertEqual(self.ui.sounds(p.b), 10)


@unittest.skipUnless(os.environ.get("NOITA_DATA_WAK"), "Set NOITA_DATA_WAK to check installed game data")
class InstalledData(unittest.TestCase):
    def test_stock_heart_pickup_and_chest_and_biome_anchors(self):
        files = {
            "data/scripts/director_helpers.lua", "data/scripts/biome_scripts.lua",
            *("data/scripts/items/" + name + ".lua"
              for name in ("heart", "heart_better", "chest_random", "chest_random_super")),
            *("data/entities/items/pickup/" + name + ".xml" for name in ("heart", "heart_better")),
        }
        found = {}
        wak = Path(os.environ["NOITA_DATA_WAK"])
        raw = wak.read_bytes()
        count, = struct.unpack_from("<I", raw, 4)
        cursor = 16
        for _ in range(count):
            offset, length, name_len = struct.unpack_from("<III", raw, cursor)
            name = raw[cursor+12:cursor+12+name_len].decode("utf-8")
            cursor += 12 + name_len
            if name in files:
                found[name] = raw[offset:offset+length].decode("utf-8")
        self.assertEqual(found.keys(), files)
        for script in ("director_helpers.lua", "biome_scripts.lua"):
            self.assertEqual(found["data/scripts/" + script].count(
                'local entity = EntityLoad( "data/entities/items/pickup/heart.xml", x, y)'), 1)
        for name in ("heart", "heart_better"):
            self.assertIn('auto_pickup="1"', found[f"data/entities/items/pickup/{name}.xml"])
            self.assertIn(f'script_item_picked_up="data/scripts/items/{name}.lua"',
                          found[f"data/entities/items/pickup/{name}.xml"])
            self.assertIn("EntityKill( entity_item )", found[f"data/scripts/items/{name}.lua"])
        for name in ("chest_random", "chest_random_super"):
            chest = found[f"data/scripts/items/{name}.lua"]
            self.assertEqual(chest.count("EntityApplyTransform( eid, x + Random(-10,10), y - 4 + Random(-5,5)  )"), 1)
            self.assertIn("for i,entity in ipairs(entities) do", chest)
            self.assertIn('"data/entities/items/pickup/heart_better.xml"', chest)
        self.assertIn(b"ui/item_move_success", (wak.parent.parent / "noita.exe").read_bytes())
        self.assertIn(b"item_move_success", (wak.parent / "audio/Desktop/ui.bank").read_bytes())


if __name__ == "__main__":
    unittest.main(verbosity=2)
