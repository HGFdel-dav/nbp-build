#pragma once
#include <math.h>
// Unit-space rig for a single front-facing portrait, independent of its pixels.
typedef struct { double dx, dy, tilt, sx, sy, hem; int face; } MSWardrobePose;
static inline MSWardrobePose MSWardrobeFrame(int row, int col) {
    const int n[] = {6,8,8,4,5,8,6,6,6};
    if (row < 0 || row > 8) row = 0;
    if (col < 0 || col >= n[row]) col = 0;
    double t = col * 6.283185307179586 / n[row], a = sin(t), b = (1-cos(t))/2;
    MSWardrobePose p = {0,0,0,1,1,0,0};
    switch (row) {
    case 0: p.sy += .025*a; p.face = col == 4; break;
    case 1: case 2: { double d = row==1 ? 1 : -1;
        p.dx = d*.038*a; p.dy = -.045*b; p.tilt = d*(.055+.05*a); break; }
    case 3: p.tilt=.13*a; p.face=2; break;
    case 4: p.dy=-.13*b; p.sy+=.055*a; p.face=3; break;
    case 5: p.dx=.035*a; p.sy-=.075*b; p.face=1; break;
    case 6: p.tilt=.06*a; p.face=2; break;
    case 7: p.dy=-.045*b; p.tilt=.08*a; break;
    case 8: p.sy-=.055*b; p.face=1; break;
    }
    p.hem = .025*a - .3*p.tilt;
    return p;
}

#include <stdint.h>
// Contiguous top-down premultiplied RGBA. dst is one 96x104 cell within the atlas.
static inline void MSWardrobePaint(const uint8_t *src, int w, int h, uint8_t *dst,
                                   int stride, int row, int col, int rose) {
    MSWardrobePose p = MSWardrobeFrame(row,col);
    double fit = fmin(78./w,78./h), c=cos(p.tilt), s=sin(p.tilt);
    for(int y=0;y<104;y++) for(int x=0;x<96;x++) {
        double dx=x+.5-(48+96*p.dx), dy=y+.5-(94+104*p.dy);
        double u=.5+(c*dx+s*dy)/(p.sx*w*fit), v=1+(-s*dx+c*dy)/(p.sy*h*fit);
        uint8_t *d=dst+y*stride+4*x;
        d[0]=d[1]=d[2]=d[3]=0;
        if(u<0||u>=1||v<0||v>=1) continue;
        const uint8_t *q=src+4*((int)(v*h)*w+(int)(u*w));
        for(int k=0;k<4;k++) d[k]=q[k];
        // Capelet: neck and waist in portrait coordinates. Clip to actual alpha.
        double side=fabs(u-.5), hem=.70+p.hem*(u-.5)*3;
        int cloth=v>.55+.18*side && v<hem && side<.26+.6*(v-.55);
        int eye=p.face==1 && fabs(side-.115)<.05 && fabs(v-.42)<.013;
        int blush=p.face==2 && pow((side-.19)/.053,2)+pow((v-.48)/.027,2)<1;
        int mouth=p.face==3 && pow((u-.5)/.034,2)+pow((v-.49)/.045,2)<1;
        if(cloth||eye||blush||mouth){
            int rgb[3]={rose?211:51,rose?84:161,rose?127:141};
            if(eye||mouth){rgb[0]=70;rgb[1]=49;rgb[2]=63;}
            else if(blush){rgb[0]=245;rgb[1]=135;rgb[2]=145;}
            else if(v>hem-.022){rgb[0]=246;rgb[1]=211;rgb[2]=147;}
            for(int k=0;k<3;k++) d[k]=(uint8_t)((3*(rgb[k]*q[3]/255)+q[k])/4);
        }
    }
}
