# COE 758 Project 2 – VGA Pong (Soccer Edition)

**Course:** COE 758 – Digital Systems Engineering  
**Tools:** VHDL, Xilinx ISE 14, ChipScope Pro, Spartan-3E (XC3S500E)

## Overview

A two-player Pong-style soccer game drawn on a VGA monitor at 640×480, 60 Hz. The whole design is in `vga_top.vhd`:

- **Timing:** the 50 MHz board clock is divided to a 25 MHz pixel clock. Horizontal and vertical counters make the sync pulses, and a once-per-frame tick runs the game logic during vertical blanking, so nothing moves mid-frame.
- **Game logic:** two paddles, each moved by a switch (SW0 for player 1, SW1 for player 2). The ball bounces off the walls and paddles, and a goal is scored when it passes through an opening in either side wall. Scores are kept in BCD.
- **Drawing:** there's no frame buffer. Each pixel's colour is worked out on the fly from its screen position, layer by layer. The layers are:
  - the field;
  - the team shields;
  - the centre line and circle;
  - the walls with goal openings;
  - the seven-segment scores;
  - the paddles and ball.
- **Output:** the sync and 24-bit RGB signals go through registers to the board's video DAC.

`vga_top.ucf` maps the pins. `vga_cs.cdc` is the ChipScope core-inserter setup used to probe the clock, frame tick and sync signals on hardware.

## Build / run

1. Open `vga_pong.xise` in Xilinx ISE 14.
2. Synthesize, implement and generate the bitstream.
3. Program the board and connect a VGA monitor.
4. Use SW0 and SW1 to move the paddles.
