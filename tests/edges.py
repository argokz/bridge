#!/usr/bin/python3
"""Run with /usr/bin/python3 tests/edges.py. No devices or input capture needed."""
from pathlib import Path
import runpy
import unittest
from unittest.mock import Mock

edge = runpy.run_path(str(Path(__file__).resolve().parents[1]/"linux"/"mostik-edges"),run_name="mostik_test")
segments = edge["segments"]
screen = (1920,1080,0,0)


class Edges(unittest.TestCase):
    def test_external(self):
        for side, rect in (("right",(1920,32,1920,1047)), ("left",(0,32,0,1047)),
                           ("top",(32,0,1887,0)), ("bottom",(32,1080,1887,1080))):
            self.assertEqual(list(segments([screen],side)),[rect])

    def test_neighbours(self):
        self.assertEqual(list(segments([screen,(1400,920,1920,0)],"right")),
                         [(1920,952,1920,1047),(3320,32,3320,887)])
        self.assertEqual(list(segments([screen,(1200,1080,-1200,0)],"left")),
                         [(-1200,32,-1200,1047)])

    def test_screen_on_device_turns_its_edge_off(self):
        m = edge["Manager"].__new__(edge["Manager"])
        m.locked, m.targets, m.peers, m.ready, m.pending = False, {}, {}, {}, {}
        m.clear_capture = m.rebuild = m.edge_send = Mock()
        device = lambda i: {"id":i,"name":i,"addr":"1","paired":True,"connected":True}
        state = {"devices":[device("tab"),device("phone")],"edges":{"left":"tab","right":"phone"},"edge_input":True}
        m.update(state)
        self.assertEqual(m.targets,{"left":"tab","right":"phone"})
        m.update({**state,"desk_peers":["tab"]})
        self.assertEqual(m.targets,{"right":"phone"})
        m.update({**state,"desk_peers":[]})
        self.assertEqual(m.targets,{"left":"tab","right":"phone"})

    def test_session_binding(self):
        manager = edge["Manager"].__new__(edge["Manager"])
        t = edge["Tablet"]({"id":"x","name":"test"},Mock(),"left")
        manager.active = None
        manager.ready = {}
        manager.pending = {"left":t}
        manager.targets = {"left":"x"}
        manager.rebuild = Mock()
        manager.reply("y",f"ready {t.token} 2800 1840")
        manager.reply("x","ready stale 2800 1840")
        manager.reply("x",f"ready {t.token} 0 1")
        self.assertFalse(manager.ready)
        manager.reply("x",f"ready {t.token} 2800 1840")
        self.assertIs(manager.ready["left"],t)
        manager.rebuild.assert_called_once()

    def test_ready_session_keeps_pinging(self):
        manager = edge["Manager"].__new__(edge["Manager"])
        t = edge["Tablet"]({"id":"x","name":"test"},Mock(),"left")
        t.send = Mock()
        manager.active = None
        manager.failed = False
        manager.ready = {}
        manager.pending = {"left":t}
        manager.targets = {"left":"x"}
        manager.rebuild = Mock()
        manager.host = Mock()
        manager.tick()
        manager.reply("x",f"ready {t.token} 2800 1840")
        t.send.reset_mock()
        manager.tick()
        t.send.assert_called_once_with("ping","L",2,"-")

    def test_keyboard(self):
        t=edge["Tablet"]({"id":"x","name":"test"},Mock(),"right")
        t.send=Mock()
        t.key(29,True)
        t.key(7,True)
        t.key(7,False)
        t.key(29,False)
        t.send.assert_called_once_with("key",7,ord("6"),1)
        self.assertFalse(t.keys)

    def test_round_trip(self):
        for side,dx,dy in (("left",8,0),("right",-8,0),("top",0,8),("bottom",0,-8)):
            t=edge["Tablet"]({"id":"x","addr":"test","name":"test"},"local",side)
            t.w,t.h=2800,1840
            t.send=Mock()
            rect=next(segments([screen],side))
            x,y,r,b=rect
            pos=((x+r)/2,(y+b)/2)
            t.enter(rect,pos)
            self.assertEqual(t.return_point(rect),(pos[0]+2*dx,pos[1]+2*dy))
            self.assertFalse(t.motion(dx,dy))
            t.button(272,True)
            self.assertTrue(t.motion(dx,dy))
            t.key(42,True)
            t.leave()
            self.assertFalse(t.keys or t.buttons)
            t.send.assert_called_with("leave")

    def test_computer_gets_raw_input(self):
        t=edge["Tablet"]({"id":"x","name":"test"},Mock(),"right")
        t.w,t.h,t.x,t.y=1000,800,10,20
        t.pc=True
        t.send=Mock()
        t.key(29,True); t.key(46,True); t.button(273,True); t.scroll(0,1); t.scroll(.001,0)
        t.ping()
        t.key(46,False); t.key(46,False)
        self.assertEqual([c.args for c in t.send.call_args_list],[("kd",29),("kd",46),("button",273,1,10,20),
            ("wheel",0,120),("ping","R",2,"29,46,273"),("ku",46)])

    def host(self):
        bus,sent=Mock(),[]
        h=edge["Host"](bus,lambda fp,p: sent.append((fp,p)),lambda fp: fp=="mac",lambda: False,Mock(),Mock())
        # Второй монитор справа, масштаб 2: 1920×1080 точек с x=1920, ниже первого на 200.
        h.monitors=[(0,0,1920,1080,1.0,"DP-1"),(1920,200,1920,1080,2.0,"DP-2")]
        h.session,h.streams="/s",{"DP-1":"/1","DP-2":"/2"}
        h.log=[]
        h.notify=lambda what,sig,*v: h.log.append((what,*v))
        return h,sent

    def test_host(self):
        h,sent=self.host()
        n="0123456789abcdef"
        self.assertFalse(h.receive("mac",f"ready {n} 100 100"))
        self.assertTrue(h.receive("evil",f"ping {n} L 2 -"))
        self.assertTrue(h.receive("mac",f"ping {n} L"))          # старая версия без клавиш
        self.assertEqual(sent,[("evil","off "+n+" denied"),("mac","off "+n+" old")])
        h.receive("mac",f"kd {n} 30")
        h.receive("mac",f"ping {n} L 2 -")
        self.assertEqual(sent[-1],("mac",f"ready {n} 3840 1280 pc"))
        h.receive("mac",f"kd {n} 30")
        self.assertFalse(h.log)                                    # до enter ввод не принимается
        h.receive("mac",f"enter {n}")
        for p in ("move {} 10 20","move {} 1930 210","move {} 3000 0","button {} 272 1 5 5","wheel {} 0 -120",
                  "kd {} 29","kd {} 46","kd {} 46","kd {} x","move {} 1"):
            h.receive("mac",p.format(n))
        self.assertEqual(h.log,[("PointerMotionAbsolute","/1",10,20),("PointerMotionAbsolute","/2",20,20),
            ("PointerMotionAbsolute","/2",2160,0),("PointerMotionAbsolute","/1",5,5),("PointerButton",272,True),
            ("PointerAxis",0,-10,2),("KeyboardKeycode",29,True),("KeyboardKeycode",46,True)])
        h.log.clear()
        h.receive("mac",f"ping {n} L 2 29,272")                    # отпускание «C» потерялось
        self.assertEqual(h.log,[("KeyboardKeycode",46,False)])
        h.log.clear()
        h.receive("mac",f"leave {n}")
        self.assertEqual(h.log,[("KeyboardKeycode",29,False),("PointerButton",272,False)])
        self.assertIsNone(h.active)
        h.idle.assert_called_once()
        h.taken.assert_called_once()

    def test_host_silence_and_close(self):
        h,sent=self.host()
        n="0123456789abcdef"
        h.receive("mac",f"ping {n} L 2 -")
        h.receive("mac",f"enter {n}")
        h.tokens["mac"]=(n,h.tokens["mac"][1]-3)
        h.tick()
        self.assertIsNone(h.active)
        self.assertEqual(sent[-1],("mac","off "+n))
        h,sent=self.host()
        h.receive("mac",f"ping {n} L 2 -")
        h.receive("mac",f"enter {n}")
        h.session_closed()
        h.receive("mac",f"ping {n} L 2 -")
        self.assertEqual(sent[-2:],[("mac","off "+n),("mac","off "+n+" blocked")])          # прервали значком GNOME — не пускаем снова

if __name__=="__main__":
    unittest.main()
