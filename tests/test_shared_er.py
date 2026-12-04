"""Run shared ER rules and two-peer Lua regression scenarios without Noita."""
import unittest

import test_coop_revival as protocols
from test_coop_revival import Peers
from test_c115 import PICKUP
from test_recovery_income_v18 import OPTIONAL


FRESH = """
    settings.emergency_lives = true
    fixture_identity = {kind='new', run='1111111111111111', rules='2222222222222222'}
    ctx.cap.run_session = {verified_identity = function() return fixture_identity end}
    if PEER == 'B' then
        globals.ew_coop_death_location = encode({death=1,x=80,y=100,ng=0,mountain=false})
    end
"""
LIVING = """
    ctx.players.B.status.is_alive=true
    entities[200].tags={}
    entities[200].c.DamageModelComponent={hp=8,max_hp=8}
    if PEER == 'B' then
        flags.ew_flag_notplayer_active=nil
    end
"""
RULES = """
    R=dofile_once('mods/quant.ew/files/system/coop_revival/rules.lua')
    E=dofile_once('mods/quant.ew/files/system/coop_revival/shared_er.lua')
    S=decode(globals.ew_coop_run_v1)
    function reserve(peer, death, tier)
        R.player(S, peer).death = death
        return R.reserve(S, peer, death, 'emergency', 100, 100, peer=='A' and 'B' or 'A',
            {price=E.price(tier), tier=tier, request=death, landing=death})
    end
"""


class SharedAccounting(unittest.TestCase):
    def fixture(self):
        p = Peers(FRESH)
        p.a.execute(RULES)
        return p

    def test_fresh_verified_opt_in_and_unknown(self):
        p = self.fixture()
        self.assertEqual(p.state(".emergency_world.version"), 4)
        self.assertEqual(p.state(".emergency_shared"), 64)
        self.assertEqual(p.state(".players.A.emergency_lives"), 0)
        self.assertEqual(p.state(".players.B.emergency_lives"), 0)
        for disable in ("fixture_identity.kind='continue'", "fixture_identity=false",
                        "settings.emergency_lives=false", "settings.enabled=false",
                        "ctx.proxy_opt.no_notplayer=false", "ctx.proxy_opt.perma_death=true"):
            with self.subTest(disable=disable):
                self.assertIsNone(Peers(FRESH + "\n" + disable).state(".emergency_world"))
        p.a.execute("""
            assert(E.authoritative(S))
            S.emergency_shared = nil
            assert(not E.authoritative(S) and R.emergency_funding(S, 'A', 32)==nil)
        """)

    def test_two_calm_spends_cancel_and_competing_shared_holds(self):
        p = self.fixture()
        p.a.execute("""
            local a=assert(reserve('A', 1, 2))
            local b=assert(reserve('B', 1, 2))
            assert(S.emergency_shared==64 and a.emergency_shared==32 and b.emergency_shared==32)
            assert(R.finish(S, 'A', 1, a.id, true) and S.emergency_shared==32)
            assert(R.finish(S, 'B', 1, b.id, true) and S.emergency_shared==0)
            assert(not R.finish(S, 'A', 1, a.id, true))
            assert(reserve('A', 2, 2)==nil)
            assert(R.emergency_funding(S, 'B', 32).shortage==32)
            assert(E.credit_mountain(S, 'B', 'mines')=='credited' and S.emergency_shared==32)
            local hold=assert(reserve('A', 2, 2))
            assert(not reserve('B', 2, 2))
            assert(R.finish(S, 'A', 2, hold.id, false) and S.emergency_shared==32)
            assert(not R.finish(S, 'A', 2, hold.id, true))
            assert(reserve('B', 2, 2))
        """)

    def test_reserve_uses_personal_first_and_partner_funds_are_unavailable(self):
        p = self.fixture()
        p.a.execute("""
            S.emergency_shared=60
            for _, claim in ipairs({'C:100:1','C:100:2'}) do
                assert(R.credit_emergency_heart(S, 'A', claim)=='credited')
            end
            assert(R.credit_emergency_heart(S, 'A', 'C:100:3')=='capped')
            assert(R.credit_emergency_heart(S, 'B', 'C:100:4')=='credited')
            local price=R.emergency_funding(S,'A',40)
            assert(price.personal==8 and price.shared==32 and price.shortage==0)
            local a=assert(reserve('A',1,3))
            local b=R.emergency_funding(S,'B',48)
            assert(b.personal==4 and b.shared==28 and b.shortage==16)
            assert(not reserve('B',1,4))
            assert(R.finish(S,'A',1,a.id,true))
            assert(S.emergency_shared==28 and S.players.A.emergency_lives==0 and S.players.B.emergency_lives==4)
            assert(R.credit_emergency_heart(S,'A','C:100:3')=='duplicate')
            S.players.B.emergency_lives=8
            assert(R.emergency_funding(S,'A',32).shortage==4)
            local receipt = S.emergency_shared_receipts.spends[tostring(a.id)]
            assert(receipt.personal==8 and receipt.shared==32 and receipt.death==1)
            S=decode(encode(S))
            assert(not R.finish(S,'A',1,a.id,true))
            assert(not E.initialize(S,fixture_identity) and S.emergency_shared==28)
        """)

    def test_caps_terminal_zero_credit_mountains_and_fixed_milestones(self):
        p = self.fixture()
        p.a.execute("""
            S.emergency_shared=40
            assert(E.credit_mountain(S,'A','snowy_depths')=='capped')
            assert(S.emergency_shared_receipts.mountains.snowy_depths.units==0)
            assert(not S.emergency_shared_receipts.mountains.mines)
            S.emergency_shared=16
            assert(E.credit_mountain(S,'B','snowy_depths')=='duplicate' and S.emergency_shared==16)
            assert(E.credit_mountain(S,'B','mines')=='credited' and S.emergency_shared==32)
            assert(E.credit_mountain(S,'A','mines')=='duplicate')
            assert(not E.credit_mountain(S,'B','jungle') and not E.credit_mountain(S,'A','1:2'))
            S.emergency_shared=80
            assert(E.credit_orb(S,'A','O:0')=='credited' and S.emergency_shared==100)
            assert(S.emergency_shared_receipts.orbs['O:0'].units==20)
            assert(E.credit_orb(S,'A','O:1')=='capped')
            assert(S.emergency_shared_receipts.orbs['O:1'].units==0)
            local t=assert(reserve('A',1,4))
            assert(R.finish(S,'A',1,t.id,true) and S.emergency_shared==52)
            assert(E.credit_orb(S,'B','O:0')=='duplicate' and E.credit_orb(S,'B','O:1')=='duplicate')
            assert(S.emergency_shared==52)
            assert(E.credit_orb(S,'B','O:128')=='credited' and S.emergency_shared==92)
            assert(E.credit_orb(S,'B','O:256')=='credited' and S.emergency_shared==100)
            assert(not E.credit_orb(S,'A','O:100') and not E.credit_orb(S,'A','O:1340'))
            assert(not E.credit_orb(S,'A','O:54'))
        """)


class SharedWitnesses(unittest.TestCase):
    def test_physical_orb_confirmation_ack_and_mirrors(self):
        p = Peers(FRESH + LIVING)
        engine = """
            entities[900] = {alive=true,tags={},c={WorldStateComponent={orbs_found_thisrun={}}}}
            function GameGetWorldStateEntity() return 900 end
            local original_value = ComponentGetValue2
            function ComponentGetValue2(component, key)
                if key=='orbs_found_thisrun' then return component[key] end
                return original_value(component, key)
            end
            function orb(item,id,filename,auto,engine_receipt)
                entities[item]={alive=true, filename=filename, tags={}, c={ItemComponent={auto_pickup=auto},
                    OrbComponent={orb_id=id}}}
                local tracked=CrossCall('ew_shared_er_orb_before',item,ctx.my_player.entity)
                if engine_receipt then table.insert(entities[900].c.WorldStateComponent.orbs_found_thisrun,id) end
                EntityKill(item)
                if tracked then CrossCall('ew_shared_er_orb_after',item,ctx.my_player.entity) end
                return tracked
            end
            physical='data/entities/items/orbs/orb_00.xml'
        """
        for lua in (p.a, p.b):
            lua.execute(engine)
        p.a.execute("""
            assert(not orb(500,0,nil,true,true))
            assert(not orb(501,3,physical,false,true))
            assert(orb(502,0,physical,false,false))
        """)
        # Remove the earlier mirrored world-stat entry. A callback without an
        # actual engine receipt at observation time cannot queue a proof.
        p.a.execute("entities[900].c.WorldStateComponent.orbs_found_thisrun={}")
        p.tick(5)
        self.assertEqual(p.state(".emergency_shared"), 64)
        p.b.execute("assert(orb(503,0,physical,false,true))")
        p.tick(2)
        self.assertEqual(p.state(".emergency_shared"), 100)
        self.assertEqual(p.state(".emergency_shared_receipts.orbs['O:0'].player"), "B")
        self.assertIsNone(p.b.eval("next(decode(globals.ew_coop_emergency_pickups_v4).items)"))
        p.a.execute("assert(orb(504,0,physical,false,true)); assert(orb(505,128,physical,false,true))")
        p.tick(2)
        self.assertEqual(p.state(".emergency_shared_receipts.orbs['O:0'].player"), "B")
        self.assertEqual(p.state(".emergency_shared_receipts.orbs['O:128'].player"), "A")
        self.assertEqual(p.state(".emergency_shared_receipts.orbs['O:128'].units"), 0)

    def test_early_guest_heart_and_orb_drop_are_distinct(self):
        def early(pair):
            pair.b.execute(PICKUP + """
                make_heart(501,'data/entities/items/pickup/heart.xml','B:director:0:100:104')
                item_pickup(501,ctx.my_player.entity,'')
                make_heart(502,'data/entities/items/pickup/heart.xml','C:3322:1')
                EntityAddTag(502,'ew_shared_er_orb_heart')
                item_pickup(502,ctx.my_player.entity,'')
                tick()
            """)
        p = Peers(FRESH + LIVING, before_first_snapshot=early)
        p.tick(2)
        self.assertEqual(p.state(".players.B.emergency_lives"), 4)
        self.assertEqual(p.state(".players.A.emergency_lives"), 0)
        self.assertIsNone(p.state(".emergency_claims['C:3322:1']"))
        self.assertEqual(p.b.eval("entities[200].c.DamageModelComponent.max_hp"), 10)
        p.a.execute(PICKUP + """
            make_heart(503,'data/entities/items/pickup/heart_better.xml','C:3322:2')
            item_pickup(503,ctx.my_player.entity,'')
        """)
        p.tick(1)
        self.assertEqual(p.state(".players.A.emergency_lives"), 4)
        self.assertEqual(p.state(".players.B.emergency_lives"), 4)

    def test_mountain_living_entry_and_host_replica_with_later_ready(self):
        p = Peers(FRESH + LIVING)
        p.tick(1)
        p.b.execute("entities[200].x=100; entities[200].y=4700")
        p.tick(2)
        self.assertIsNone(p.state(".emergency_shared_receipts.mountains.snowy_depths"))
        p.a.execute("entities[200].x=100; entities[200].y=4700")
        p.tick(2)
        self.assertEqual(p.state(".emergency_shared_receipts.mountains.snowy_depths.units"), 0)
        self.assertIsNone(p.state(".emergency_shared_receipts.mountains.mines"))
        p.a.execute("entities[100].x=36000; entities[100].y=1100")
        p.tick(2)
        self.assertIsNone(p.state(".emergency_shared_receipts.mountains.mines"))
        p.a.execute("entities[100].x=0")
        p.b.execute("entities[200].y=1100")
        p.a.execute("entities[200].y=1100")
        p.tick(2)
        self.assertEqual(p.state(".emergency_shared_receipts.mountains.mines.units"), 0)
        self.assertIsNone(p.state(".emergency_shared_receipts.mountains.coal_pits"))
        p.a.execute("""
            ctx.my_player.status.is_alive=false; flags.ew_flag_notplayer_active=true
        """)
        p.tick(1)
        p.a.execute("""
            ctx.my_player.status.is_alive=true; flags.ew_flag_notplayer_active=nil; entities[100].y=2700
        """)
        p.tick(2)
        self.assertIsNone(p.state(".emergency_shared_receipts.mountains.coal_pits"))
        p.a.execute("entities[100].y=2200")
        p.tick(1)
        p.a.execute("entities[100].y=2700")
        p.tick(2)
        self.assertEqual(p.state(".emergency_shared_receipts.mountains.coal_pits.units"), 0)

    def test_mountain_notice_is_one_host_result_for_both_peers(self):
        p = Peers(FRESH + LIVING + """
            mountain_notices={}
            function GamePrint(text) table.insert(mountain_notices,text) end
        """)
        p.a.execute("""
            local s=decode(globals.ew_coop_run_v1)
            s.emergency_shared=16
            receive('A','snapshot',encode({s}))
        """)
        p.tick(1)
        for dest in (1100, 1800, 1100, 2700, 3000, 2700):
            p.a.execute(f"entities[100].x=100; entities[100].y={dest}")
            p.tick(2)
        p.a.execute("coop.on_should_send_updates()")
        p.flush()
        for peer in (p.a, p.b):
            self.assertEqual(list(peer.globals().mountain_notices.values()), [
                "Holy Mountain +16 shared ER (16 to 32)",
                "Holy Mountain floor already met (32 shared ER, minimum 32)",
            ])
        self.assertEqual(p.state(".emergency_shared"), 32)
        self.assertEqual(p.state(".emergency_shared_receipts.mountains.mines.units"), 16)
        self.assertEqual(p.state(".emergency_shared_receipts.mountains.coal_pits.units"), 0)

        visible = p.a.eval("globals.ew_coop_run_v1")
        p.b.globals().baseline = visible
        p.b.execute("""
            local saved=decode(baseline)
            local duplicate={run=saved.emergency_world.run,rules=saved.emergency_world.rules,
                key='mines',before=16,after=32}
            receive('A','snapshot',encode({saved,duplicate}))
            duplicate.key='snowy_depths'
            receive('B','snapshot',encode({saved,duplicate}))
            duplicate.run='3333333333333333'
            receive('A','snapshot',encode({saved,duplicate}))
        """)
        self.assertEqual(len(p.b.globals().mountain_notices), 2)


class SharedSettlement(unittest.TestCase):
    def test_paid_controls_leave_space_for_the_free_mountain_prompt(self):
        p = Peers(FRESH + OPTIONAL)
        p.b.execute("""
            local draw=GuiText
            function GuiText(gui,x,y,text)
                if text=='[Space] ' then free_y=y end
                if text=='Arrows, WASD or click' then paid_y=y end
                draw(gui,x,y,text)
            end
        """)
        for width in (427,320):
            with self.subTest(width=width):
                p.b.globals().screen_w=width
                p.tick(4)
                separation=p.b.eval("free_y-paid_y")
                self.assertGreater(separation, 11+8, "also reserve the paid cancel row")

    def test_mountain_space_wins_against_visible_or_in_flight_paid_offer(self):
        for race in (False, True):
            with self.subTest(delayed_paid_submit=race):
                p = Peers(FRESH + OPTIONAL + """
                    function InputIsKeyJustDown(key) return key == fixture_key end
                    function InputIsKeyDown(key) return key == fixture_key end
                """)
                p.a.execute("""
                    local s=decode(globals.ew_coop_run_v1)
                    s.players.A.emergency_lives=8; s.players.B.emergency_lives=8
                    receive('A','snapshot',encode({s}));coop.on_should_send_updates()
                """)
                p.flush()
                tools = protocols.EmergencyLivesTests()
                keys = tools.code(p, price=32)
                paid = []

                if race:
                    def delay_submit(method, payload):
                        queue = paid if method == "emergency_quote_submit" else p.q
                        queue.append(("B", method, payload))

                    p.b.globals().SEND = delay_submit
                    for key in keys:
                        tools.press(p, key)
                        p.tick(1)
                    self.assertEqual(len(paid), 1, "production quote must have actually submitted")
                    self.assertIsNone(p.state(".players.B.pending"))

                tools.press(p, 44)
                p.tick(20)
                self.assertEqual(p.b.eval("calls.deserialize"), 1)
                if race:
                    p.q.extend(paid)
                    p.flush()
                    p.tick(30)
                self.assertEqual(p.state(".emergency_shared"), 64)
                self.assertEqual(p.state(".players.A.emergency_lives"), 8)
                self.assertEqual(p.state(".players.B.emergency_lives"), 8)
                self.assertEqual(len(p.state(".emergency_shared_receipts.spends")), 0)
                self.assertEqual(p.state(".players.B.returns['0:2']"), 1)
                self.assertIsNone(p.state(".players.B.pending"))
                self.assertEqual(p.b.eval("calls.deserialize"), 1)

    def test_rebound_direction_stays_with_paid_entry(self):
        p = Peers(FRESH + OPTIONAL + """
            function InputIsKeyJustDown(key) return key == fixture_key end
            function InputIsKeyDown(key) return key == fixture_key end
        """)
        tools = protocols.EmergencyLivesTests()
        keys = tools.code(p, price=32)
        p.b.globals().held_key = keys[1]
        tools.press(p, keys[0])
        p.b.execute("settings['quant.ew.rebind_mountain_return']=tostring(held_key)")
        p.tick(2)
        tools.press(p, keys[1])
        p.tick(10)
        self.assertIsNone(p.state(".players.B.pending"))
        self.assertIsNone(p.b.eval("calls.deserialize"))
        self.assertEqual(p.state(".emergency_shared"), 64)

    def test_contested_offer_waits_with_exact_debit_using_existing_placement(self):
        p = Peers(FRESH)
        tools = protocols.EmergencyLivesTests()
        scope = "mods/quant.ew/files/system/coop_revival/"
        p.a.execute(f"""
            local danger = dofile_once('{scope}emergency_danger.lua')
            danger.sample = function() return 1.65 end
        """)
        p.b.execute(PICKUP + """
            globals.ew_coop_death = '1'
            -- A previously confirmed heart receipt arriving in the same run.
        """)
        p.a.globals().receive("B", "emergency_pickups",
            p.a.eval("encode({'1111111111111111','2222222222222222',{{'C:1002:2','normal'}}})"))
        p.flush()
        self.assertEqual(p.state(".players.B.emergency_lives"), 4)
        p.tick(3)
        keys = tools.code(p, price=40)
        tools.press(p, keys[0])
        p.b.execute("blocked=true")
        for key in keys[1:]:
            tools.press(p, key)
        p.tick(30)
        self.assertEqual(p.state(".emergency_shared"), 64)
        self.assertEqual(p.state(".players.B.emergency_lives"), 4)
        p.b.execute("blocked=false")
        p.tick(60)
        self.assertEqual(p.state(".emergency_shared"), 28)
        self.assertEqual(p.state(".players.B.emergency_lives"), 0)
        self.assertEqual(p.state(".players.B.resolved"), 1)
        self.assertEqual(p.b.eval("entities[ctx.my_player.entity].belongings.wands[1]"), "wand A")
        p.tick(75)
        self.assertEqual(p.state(".emergency_shared"), 28)


if __name__ == "__main__":
    unittest.main()
