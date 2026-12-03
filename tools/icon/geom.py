# Shared geometry (points, y-up, canvas W x H). Used for the Python preview AND to generate Swift.
import math
W, H = 30.0, 19.0
YOFF = 1.0
def bez(p0,p1,p2,p3,n=24):
    out=[]
    for i in range(n+1):
        t=i/n; u=1-t
        out.append((u**3*p0[0]+3*u*u*t*p1[0]+3*u*t*t*p2[0]+t**3*p3[0], u**3*p0[1]+3*u*u*t*p1[1]+3*u*t*t*p2[1]+t**3*p3[1]))
    return out
def ellipse(cx,cy,rx,ry,n=40,rot=0):
    c,s=math.cos(rot),math.sin(rot)
    return [(cx+rx*math.cos(2*math.pi*i/n)*c-ry*math.sin(2*math.pi*i/n)*s, cy+rx*math.cos(2*math.pi*i/n)*s+ry*math.sin(2*math.pi*i/n)*c) for i in range(n)]
def leg(x, top, bottom, w, lean):
    # trapezoid leg with rounded foot pointing forward (lean = forward offset of foot)
    foot = ellipse(x+lean+w*0.15, bottom+0.9, w*0.75, 0.95, 20)
    body = [(x-w/2, top), (x+w/2, top), (x+w/2+lean*0.6, bottom+1.0), (x-w/2+lean*0.6, bottom+1.0)]
    return body, foot
OUT = (0.24,0.13,0.02)       # dark brown outline
SKIN = (0.64,0.78,0.24)
SKIN_FAR = (0.46,0.60,0.14)
CLAW = (1.0,0.97,0.86)
shapes = []   # (kind, points, fill, stroke_width)
# far legs (behind), darker
for x,lean in [(8.2,-1.6),(18.4,1.6)]:
    b,f = leg(x, 7.4, 1.6, 2.3, lean)
    shapes += [("poly", b, SKIN_FAR, 0.9), ("poly", f, SKIN_FAR, 0.9)]
# tail (pointed)
shapes.append(("poly", [(6.2,8.6),(0.5,5.0),(6.8,6.2)], SKIN, 0.9))
# neck + head
neck = [(19.0,6.6),(23.8,9.4),(24.2,12.4),(19.4,10.6)]
shapes.append(("poly", neck, SKIN, 0.9))
head = ellipse(26.3,11.6,3.1,2.45,40,0.15)
shapes.append(("poly", head, SKIN, 0.9))
# near legs
for x,lean in [(6.6,-1.6),(15.8,1.8)]:
    b,f = leg(x, 7.4, 0.5, 2.7, lean)
    shapes += [("poly", b, SKIN, 0.9), ("poly", f, SKIN, 0.9)]
# shell rim
rim = bez((4.2,7.0),(4.2,6.0),(4.8,5.8),(5.8,5.8),6)+bez((19.4,5.8),(20.4,5.8),(21.0,6.1),(21.0,7.2),6)+[(20.8,8.4),(4.4,8.4)]
shapes.append(("poly", rim, (0.85,0.55,0.07), 0.9))
# shell dome
dome = bez((4.8,8.0),(4.8,14.2),(8.6,17.3),(12.6,17.3))+bez((12.6,17.3),(16.6,17.3),(20.4,14.2),(20.4,8.0))[1:]
shapes.append(("dome", dome, None, 1.0))
# scutes: hexagon in centre + side plates (lines), drawn clipped to dome
cx,cy=12.6,12.2
hexagon=[(cx+3.0*math.cos(math.pi/6+i*math.pi/3), cy+2.7*math.sin(math.pi/6+i*math.pi/3)) for i in range(6)]
spokes=[]
for i in range(6):
    a=math.pi/6+i*math.pi/3
    spokes.append([(cx+3.0*math.cos(a), cy+2.7*math.sin(a)), (cx+9*math.cos(a), cy+8*math.sin(a))])
highlight = ellipse(9.2,15.0,1.9,0.8,24,0.5)
eye = (27.2,12.3,0.9)
glint = (27.5,12.65,0.34)
mouth = [(28.0,10.4),(29.0,10.9)]
# claws: 2 bold cream pointed claws sticking forward out of the toe of every foot
def claws(x,lean,bottom,w,n):
    fx=x+lean+w*0.15; rx=w*0.75; cy=bottom+0.9
    d = 1 if lean>=0 else -1
    out=[]
    for o in ([0.45,-0.45] if n>=3 else [0.0]):
        bx = fx + d*(rx*0.70)
        by = cy - 0.15 + o
        tip = (bx + d*1.6, by - 0.55)
        out.append([(bx, by+0.5), tip, (bx - d*0.1, by-0.5)])
    return out
clawpolys = claws(6.6,-1.6,0.5,2.7,3)+claws(15.8,1.8,0.5,2.7,3)+claws(8.2,-1.6,1.6,2.3,2)+claws(18.4,1.6,1.6,2.3,2)
