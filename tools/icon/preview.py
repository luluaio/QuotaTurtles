from PIL import Image, ImageDraw
from geom import *
SS=32
def render(scale):
    k=scale*SS; w,h=int(W*k),int(H*k)
    img=Image.new('RGBA',(w,h),(0,0,0,0)); d=ImageDraw.Draw(img)
    P=lambda pts:[(x*k,(H-y-YOFF)*k) for x,y in pts]
    col=lambda c,a=255:(int(c[0]*255),int(c[1]*255),int(c[2]*255),a)
    for kind,pts,fill,sw in shapes:
        if kind=="dome":
            mask=Image.new('L',(w,h),0); ImageDraw.Draw(mask).polygon(P(pts),fill=255)
            layer=Image.new('RGBA',(w,h),(0,0,0,0)); ld=ImageDraw.Draw(layer)
            top,bot=17.3,8.0
            for yy in range(int((H-top-YOFF)*k),int((H-bot-YOFF)*k)+1):
                t=(yy/k-(H-top-YOFF))/(top-bot)
                c1,c2,c3=(1.0,0.90,0.42),(0.99,0.74,0.14),(0.82,0.50,0.04)
                c=[c1[i]+(c2[i]-c1[i])*min(1,t*2) if t<0.5 else c2[i]+(c3[i]-c2[i])*(t*2-1) for i in range(3)]
                ld.line([(0,yy),(w,yy)],fill=col(c))
            ld.polygon(P(hexagon),fill=col((1.0,0.83,0.30)),outline=col((0.55,0.32,0.02)),width=int(0.8*k))
            for s in spokes: ld.line(P(s),fill=col((0.55,0.32,0.02)),width=int(0.8*k))
            ld.ellipse  # noop
            ld.polygon(P(highlight),fill=(255,250,215,210))
            img.paste(layer,(0,0),mask)
            d.line(P(pts+[pts[0]]),fill=col(OUT),width=int(sw*k),joint='curve')
        else:
            d.polygon(P(pts),fill=col(fill))
            d.line(P(pts+[pts[0]]),fill=col(OUT),width=int(sw*k),joint='curve')
    ex,ey,er=eye; d.ellipse([ (ex-er)*k,(H-ey-YOFF-er)*k,(ex+er)*k,(H-ey-YOFF+er)*k],fill=(20,15,5,255))
    gx,gy,gr=glint; d.ellipse([ (gx-gr)*k,(H-gy-YOFF-gr)*k,(gx+gr)*k,(H-gy-YOFF+gr)*k],fill=(255,255,255,240))
    d.line(P(mouth),fill=col(OUT),width=int(0.6*k))
    for c in clawpolys:
        d.polygon(P(c),fill=col(CLAW)); d.line(P(c+[c[0]]),fill=col(OUT),width=int(0.3*k),joint='curve')
    return img.resize((int(W*scale),int(H*scale)),Image.LANCZOS)
im2=render(2); im1=render(1)
def on(img,bg):
    b=Image.new('RGBA',img.size,bg); b.alpha_composite(img); return b
big=Image.new('RGBA',(int(W*8)*2+30,int(H*8)+20),(128,128,128,255))
big.paste(on(im1.resize((int(W*8),int(H*8)),Image.NEAREST),(236,236,236,255)),(10,10))
big.paste(on(im2.resize((int(W*8),int(H*8)),Image.LANCZOS),(32,32,32,255)),(int(W*8)+20,10))
big.save('pv_big_v6.png')
real=Image.new('RGBA',(200,60),(128,128,128,255))
real.paste(on(im1,(236,236,236,255)),(5,5)); real.paste(on(im1,(32,32,32,255)),(40,5))
real.paste(on(im2,(236,236,236,255)),(75,5)); real.paste(on(im2,(32,32,32,255)),(135,5))
real.resize((600,180),Image.NEAREST).save('pv_real_v6.png')
