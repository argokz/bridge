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
        manager.tick()
        manager.reply("x",f"ready {t.token} 2800 1840")
        t.send.reset_mock()
        manager.tick()
        t.send.assert_called_once_with("ping","L")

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

if __name__=="__main__":
    unittest.main()
