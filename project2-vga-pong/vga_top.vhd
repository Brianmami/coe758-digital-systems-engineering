--------------------------------------------------------------------------------
-- vga_top.vhd
-- COE758 Project 2 - VGA Pong-style soccer game (Spartan-3E)
--
-- Overall flow:
--   50 MHz clk -> clk_div -> clk25 (25 MHz pixel clock) -> DAC_CLK
--   clk25 -> counters (hcount 0..799, vcount 0..524) -> frame_tick (~60 Hz)
--   frame_tick -> game process (paddles, ball, collisions, score)
--   hcount/vcount + game state -> draw process (combinational pixel colour)
--   draw -> outputs process (registered H/V sync and R/G/B to the DAC)
--
-- No frame buffer is used: the colour of each pixel is computed on the fly
-- from the current (hcount, vcount) position ("racing the beam").
--------------------------------------------------------------------------------
library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.NUMERIC_STD.ALL;

entity vga_top is
    Port ( clk     : in  STD_LOGIC;                      -- 50 MHz board clock
           SW0     : in  STD_LOGIC;                      -- Player 1 paddle: 1 = up, 0 = down
           SW1     : in  STD_LOGIC;                      -- Player 2 paddle: 1 = up, 0 = down
           SW2     : in  STD_LOGIC;                      -- (unused)
           SW3     : in  STD_LOGIC;                      -- (unused)
           H       : out STD_LOGIC;                      -- Horizontal sync (active low)
           V       : out STD_LOGIC;                      -- Vertical sync (active low)
           DAC_CLK : out STD_LOGIC;                      -- Pixel clock to the video DAC
           Rout    : out STD_LOGIC_VECTOR (7 downto 0);  -- Red   (8-bit)
           Gout    : out STD_LOGIC_VECTOR (7 downto 0);  -- Green (8-bit)
           Bout    : out STD_LOGIC_VECTOR (7 downto 0)); -- Blue  (8-bit)
end vga_top;

architecture Behavioral of vga_top is

    ----------------------------------------------------------------------------
    -- VGA 640x480 @ 60 Hz timing (in pixel clocks / lines)
    -- Horizontal: 640 visible + 16 front porch + 96 sync + 48 back porch = 800
    -- Vertical:   480 visible + 10 front porch +  2 sync + 33 back porch = 525
    -- (back porch is not a constant; it is whatever remains before TOTAL)
    ----------------------------------------------------------------------------
    constant H_ACTIVE  : integer := 640;
    constant H_FP      : integer := 16;
    constant H_SYNC    : integer := 96;
    constant H_TOTAL   : integer := 800;
    constant V_ACTIVE  : integer := 480;
    constant V_FP      : integer := 10;
    constant V_SYNC    : integer := 2;
    constant V_TOTAL   : integer := 525;

    ----------------------------------------------------------------------------
    -- Playing field: white border 10 px thick
    -- Outer edge of border: x 30..609, y 30..449
    -- Inner playing area:   x 40..599, y 40..439
    ----------------------------------------------------------------------------
    constant BORDER    : integer := 10;
    constant OUT_L     : integer := 30;
    constant OUT_R     : integer := 610;
    constant OUT_T     : integer := 30;
    constant OUT_B     : integer := 450;
    constant IN_L      : integer := OUT_L + BORDER;   -- 40
    constant IN_R      : integer := OUT_R - BORDER;   -- 600
    constant IN_T      : integer := OUT_T + BORDER;   -- 40
    constant IN_B      : integer := OUT_B - BORDER;   -- 440

    -- Goal openings (gaps in the left/right walls), y 170..309
    constant GATE_T    : integer := 170;
    constant GATE_B    : integer := 310;

    -- Centre line (x 318..321) and centre circle ring (radius 47..50)
    constant MID_X0    : integer := 318;
    constant MID_X1    : integer := 322;
    constant CIRC_X    : integer := 320;
    constant CIRC_Y    : integer := 240;
    constant R_OUT     : integer := 50;
    constant R_IN      : integer := 47;

    -- Seven-segment score digits: 12x20 px each, top at y = 5
    constant DIG_W     : integer := 12;
    constant DIG_H     : integer := 20;
    constant DIG_Y     : integer := 5;
    constant S1_TENS_X : integer := 270;   -- Player 1 score (left of centre)
    constant S1_ONES_X : integer := 286;
    constant S2_TENS_X : integer := 342;   -- Player 2 score (right of centre)
    constant S2_ONES_X : integer := 358;

    -- Team emblems (shields) drawn on each half of the field
    constant EMB1_CX   : integer := 180;   -- Left shield centre x (blue + star)
    constant EMB2_CX   : integer := 460;   -- Right shield centre x (red + chevrons)
    constant EMB_Y0    : integer := 205;   -- Top of both shields
    constant EMB_SY    : integer := 32;    -- Star centre offset from shield top

    -- Paddles: 10x60 px, move 4 px per frame
    constant PAD_W     : integer := 10;
    constant PAD_H     : integer := 60;
    constant P1_X      : integer := 60;    -- Left paddle x position (fixed)
    constant P2_X      : integer := 570;   -- Right paddle x position (fixed)
    constant PAD_SPEED : integer := 4;

    -- Ball: 10x10 px square, moves 3 px per frame on each axis (45 degrees)
    constant BALL      : integer := 10;
    constant SPEED     : integer := 3;
    constant BALL_X0   : integer := 315;   -- Start/serve position (centre)
    constant BALL_Y0   : integer := 235;

    subtype byte is std_logic_vector(7 downto 0);

    ----------------------------------------------------------------------------
    -- bcd_inc: increment a 2-digit BCD score (upper nibble = tens,
    -- lower nibble = ones). Ones 9 -> 0 carries into tens; 99 wraps to 00.
    ----------------------------------------------------------------------------
    function bcd_inc(s : unsigned(7 downto 0)) return unsigned is
        variable tens : unsigned(3 downto 0) := s(7 downto 4);
        variable ones : unsigned(3 downto 0) := s(3 downto 0);
    begin
        if ones = 9 then
            ones := (others => '0');
            if tens = 9 then
                tens := (others => '0');
            else
                tens := tens + 1;
            end if;
        else
            ones := ones + 1;
        end if;
        return tens & ones;
    end function;

    ----------------------------------------------------------------------------
    -- seg7: BCD digit -> seven-segment pattern "abcdefg"
    -- bit 6 = a (top), 5 = b (top right), 4 = c (bottom right),
    -- 3 = d (bottom), 2 = e (bottom left), 1 = f (top left), 0 = g (middle)
    ----------------------------------------------------------------------------
    function seg7(d : unsigned(3 downto 0)) return std_logic_vector is
    begin
        case to_integer(d) is
            when 0      => return "1111110";
            when 1      => return "0110000";
            when 2      => return "1101101";
            when 3      => return "1111001";
            when 4      => return "0110011";
            when 5      => return "1011011";
            when 6      => return "1011111";
            when 7      => return "1110000";
            when 8      => return "1111111";
            when others => return "1111011";   -- 9
        end case;
    end function;

    ----------------------------------------------------------------------------
    -- digit_on: true if pixel (x,y) is on a lit segment of a digit whose
    -- top-left corner is (x0,y0). Each segment is a 3-px-thick strip inside
    -- the 12x20 digit box (dx, dy = position inside the box).
    ----------------------------------------------------------------------------
    function digit_on(x, y, x0, y0 : integer; p : std_logic_vector(6 downto 0)) return boolean is
        variable dx, dy : integer;
    begin
        -- Outside the digit's bounding box -> nothing to draw
        if x < x0 or x >= x0 + DIG_W or y < y0 or y >= y0 + DIG_H then
            return false;
        end if;
        dx := x - x0;
        dy := y - y0;
        return (p(6) = '1' and dy <= 2)                  -- a: top bar
            or (p(5) = '1' and dx >= 9 and dy <= 10)     -- b: upper right
            or (p(4) = '1' and dx >= 9 and dy >= 10)     -- c: lower right
            or (p(3) = '1' and dy >= 17)                 -- d: bottom bar
            or (p(2) = '1' and dx <= 2 and dy >= 10)     -- e: lower left
            or (p(1) = '1' and dx <= 2 and dy <= 10)     -- f: upper left
            or (p(0) = '1' and dy >= 9 and dy <= 11);    -- g: middle bar
    end function;

    ----------------------------------------------------------------------------
    -- shield_part: classifies pixel (x,y) against a shield shape centred at
    -- cx with top edge y0. Shape = 61 px wide rectangle for the first 40
    -- rows, then tapers to a point at the bottom (70 rows tall).
    -- Returns 0 = outside, 1 = white outline (3 px), 2 = inside fill.
    ----------------------------------------------------------------------------
    function shield_part(x, y, cx, y0 : integer) return integer is
        variable ax, dy : integer;
    begin
        -- Quick bounding-box reject
        if y < y0 or y >= y0 + 70 or x < cx - 30 or x > cx + 30 then
            return 0;
        end if;
        ax := abs(x - cx);      -- horizontal distance from centre
        dy := y - y0;           -- rows below the top of the shield
        -- Outside the outer outline (straight sides, then the tapering tip)
        if (dy < 40 and ax > 30) or (dy >= 40 and ax > 70 - dy) then
            return 0;
        end if;
        -- Inside the inner outline (outline inset by 3 px) -> fill
        if dy >= 3 and dy <= 65 and
           ((dy < 40 and ax <= 27) or (dy >= 40 and ax <= 65 - dy)) then
            return 2;
        end if;
        -- Between outer and inner outlines -> white border
        return 1;
    end function;

    ----------------------------------------------------------------------------
    -- star_on: 4-pointed star centred at (cx,cy), built as the union of a
    -- tall diamond (4|dx| + |dy| <= 20) and a wide diamond (|dx| + 4|dy| <= 20).
    ----------------------------------------------------------------------------
    function star_on(x, y, cx, cy : integer) return boolean is
        variable ax, ay : integer;
    begin
        ax := abs(x - cx);
        ay := abs(y - cy);
        return (4 * ax + ay <= 20) or (4 * ay + ax <= 20);
    end function;

    ----------------------------------------------------------------------------
    -- chevrons_on: two V-shaped bands within 20 px of centre cx.
    -- t = y - y0 - |dx| is constant along a "V" line, so a range of t gives
    -- a band 7 px thick. Two ranges -> two chevrons.
    ----------------------------------------------------------------------------
    function chevrons_on(x, y, cx, y0 : integer) return boolean is
        variable ax, t : integer;
    begin
        ax := abs(x - cx);
        if ax > 20 then
            return false;
        end if;
        t := y - y0 - ax;
        return (t >= 14 and t <= 20) or (t >= 28 and t <= 34);
    end function;

    ----------------------------------------------------------------------------
    -- Signals
    ----------------------------------------------------------------------------
    signal clk25      : std_logic := '0';                     -- 25 MHz pixel clock
    signal hcount     : unsigned(9 downto 0) := (others => '0'); -- pixel column 0..799
    signal vcount     : unsigned(9 downto 0) := (others => '0'); -- line 0..524
    signal frame_tick : std_logic := '0';                     -- 1-cycle pulse per frame

    -- Game state (updated once per frame)
    signal ball_x     : integer range 0 to 1023 := BALL_X0;   -- ball top-left x
    signal ball_y     : integer range 0 to 1023 := BALL_Y0;   -- ball top-left y
    signal ball_right : std_logic := '1';                     -- 1 = moving right
    signal ball_down  : std_logic := '1';                     -- 1 = moving down
    signal ball_out   : std_logic := '0';                     -- 1 = goal scored, ball leaving field
    signal p1_y       : integer range 0 to 1023 := 210;       -- left paddle top y
    signal p2_y       : integer range 0 to 1023 := 210;       -- right paddle top y
    signal score1     : unsigned(7 downto 0) := (others => '0'); -- player 1 score (BCD)
    signal score2     : unsigned(7 downto 0) := (others => '0'); -- player 2 score (BCD)

    -- Combinational colour of the current pixel (registered in 'outputs')
    signal r_next, g_next, b_next : byte;

    -- Debug-only signals: 'keep' stops synthesis from optimising them away
    -- so they can be probed (e.g. with ChipScope). 'blank' is not used
    -- by the design itself.
signal blank : std_logic;
attribute keep : string;
attribute keep of blank, frame_tick, clk25 : signal is "true";


begin

    -- Blanking flag: high outside the 640x480 visible area (debug only)
	blank <= '1' when (hcount >= 640 or vcount >= 480) else '0';

    ----------------------------------------------------------------------------
    -- CLOCK DIVIDER: 50 MHz -> 25 MHz
    -- clk25 toggles on every rising edge of clk, so its period is two clk
    -- periods (divide by 2). 25 MHz is close to the 25.175 MHz VGA standard.
    ----------------------------------------------------------------------------
    clk_div : process(clk)
    begin
        if rising_edge(clk) then
            clk25 <= not clk25;
        end if;
    end process;

    -- The DAC samples R/G/B on the same pixel clock
    DAC_CLK <= clk25;

    ----------------------------------------------------------------------------
    -- HORIZONTAL / VERTICAL COUNTERS
    -- hcount counts pixels 0..799 on each clk25 (line rate 25M/800 = 31.25 kHz)
    -- vcount advances when hcount wraps, 0..524 (frame rate 25M/(800*525)
    -- = ~59.5 Hz).
    ----------------------------------------------------------------------------
    counters : process(clk25)
    begin
        if rising_edge(clk25) then
            if hcount = H_TOTAL - 1 then
                hcount <= (others => '0');          -- end of line
                if vcount = V_TOTAL - 1 then
                    vcount <= (others => '0');      -- end of frame
                else
                    vcount <= vcount + 1;           -- next line
                end if;
            else
                hcount <= hcount + 1;               -- next pixel
            end if;

            -- frame_tick: one-clock pulse at the end of the last visible line
            -- (start of vertical blanking). This is the ~60 Hz "game clock":
            -- the game updates once per frame, while nothing is being drawn,
            -- so objects never move halfway through a frame (no tearing).
            if hcount = H_TOTAL - 1 and vcount = V_ACTIVE - 1 then
                frame_tick <= '1';
            else
                frame_tick <= '0';
            end if;
        end if;
    end process;

    ----------------------------------------------------------------------------
    -- GAME LOGIC: paddle movement, ball movement, collisions, scoring.
    -- Runs on clk25 but only acts when frame_tick = '1' (clock enable),
    -- i.e. once per frame. Ball speed = 3 px/frame = ~180 px/s.
    ----------------------------------------------------------------------------
    game : process(clk25)
    begin
        if rising_edge(clk25) then
            if frame_tick = '1' then

                ----------------------------------------------------------------
                -- Paddle 1 (SW0): up when switch is 1, down when 0.
                -- Checks before moving keep the paddle inside the field.
                ----------------------------------------------------------------
                if SW0 = '1' then
                    if p1_y >= IN_T + PAD_SPEED then
                        p1_y <= p1_y - PAD_SPEED;
                    end if;
                else
                    if p1_y + PAD_H + PAD_SPEED <= IN_B then
                        p1_y <= p1_y + PAD_SPEED;
                    end if;
                end if;

                -- Paddle 2 (SW1): same behaviour
                if SW1 = '1' then
                    if p2_y >= IN_T + PAD_SPEED then
                        p2_y <= p2_y - PAD_SPEED;
                    end if;
                else
                    if p2_y + PAD_H + PAD_SPEED <= IN_B then
                        p2_y <= p2_y + PAD_SPEED;
                    end if;
                end if;

                ----------------------------------------------------------------
                -- BALL AFTER A GOAL (ball_out = '1')
                -- Ball keeps travelling through the goal with no collisions.
                -- When it reaches the screen edge it is reset to the centre
                -- and served in the opposite horizontal direction.
                ----------------------------------------------------------------
                if ball_out = '1' then
                    if (ball_right = '0' and ball_x < SPEED) or
                       (ball_right = '1' and ball_x + BALL > H_ACTIVE - SPEED) then
                        -- Reached screen edge: re-serve from centre
                        ball_x     <= BALL_X0;
                        ball_y     <= BALL_Y0;
                        ball_out   <= '0';
                        ball_right <= not ball_right;
                    else
                        -- Keep moving off the field
                        if ball_right = '1' then
                            ball_x <= ball_x + SPEED;
                        else
                            ball_x <= ball_x - SPEED;
                        end if;
                        if ball_down = '1' then
                            ball_y <= ball_y + SPEED;
                        else
                            ball_y <= ball_y - SPEED;
                        end if;
                    end if;

                ----------------------------------------------------------------
                -- NORMAL PLAY: collision detection.
                -- Every check looks ahead: "would the next 3 px step hit
                -- something?" If yes, the direction flips instead of moving.
                ----------------------------------------------------------------
                else
                    -------- Horizontal: ball moving LEFT --------
                    if ball_right = '0' then
                        -- Paddle 1 hit: ball's left edge is within a SPEED-wide
                        -- window at the paddle's right face (x = 67..70), AND
                        -- the ball overlaps the paddle vertically.
                        -- The window is needed because the ball moves 3 px at a
                        -- time and could skip over an exact-equality test.
                        if ball_x <= P1_X + PAD_W and ball_x >= P1_X + PAD_W - SPEED and
                           ball_y + BALL > p1_y and ball_y < p1_y + PAD_H then
                            ball_right <= '1';                  -- bounce right
                        -- Reached the left wall
                        elsif ball_x < IN_L + SPEED then
                            -- Ball fully inside the goal opening -> GOAL
                            if ball_y >= GATE_T and ball_y + BALL <= GATE_B then
                                ball_out <= '1';
                                ball_x   <= ball_x - SPEED;
                                score2   <= bcd_inc(score2);    -- player 2 scores
                            else
                                ball_right <= '1';              -- bounce off wall
                            end if;
                        else
                            ball_x <= ball_x - SPEED;           -- free movement
                        end if;

                    -------- Horizontal: ball moving RIGHT (mirror of above) --------
                    else
                        -- Paddle 2 hit: ball's right edge within window at the
                        -- paddle's left face (x = 570..573) + vertical overlap
                        if ball_x + BALL >= P2_X and ball_x + BALL <= P2_X + SPEED and
                           ball_y + BALL > p2_y and ball_y < p2_y + PAD_H then
                            ball_right <= '0';                  -- bounce left
                        -- Reached the right wall
                        elsif ball_x + BALL > IN_R - SPEED then
                            if ball_y >= GATE_T and ball_y + BALL <= GATE_B then
                                ball_out <= '1';
                                ball_x   <= ball_x + SPEED;
                                score1   <= bcd_inc(score1);    -- player 1 scores
                            else
                                ball_right <= '0';              -- bounce off wall
                            end if;
                        else
                            ball_x <= ball_x + SPEED;           -- free movement
                        end if;
                    end if;

                    -------- Vertical: bounce off top/bottom walls --------
                    if ball_down = '1' then
                        if ball_y + BALL > IN_B - SPEED then
                            ball_down <= '0';                   -- hit bottom
                        else
                            ball_y <= ball_y + SPEED;
                        end if;
                    else
                        if ball_y < IN_T + SPEED then
                            ball_down <= '1';                   -- hit top
                        else
                            ball_y <= ball_y - SPEED;
                        end if;
                    end if;
                end if;

            end if;
        end if;
    end process;

    ----------------------------------------------------------------------------
    -- DRAW (combinational): decides the colour of the pixel at (hcount,vcount).
    -- Painter's algorithm: start with the background, then each later 'if'
    -- overwrites the colour. Whatever is checked LAST is drawn on TOP:
    --   field -> emblems -> centre line -> centre circle -> border/goals
    --   -> scores -> paddle 1 -> paddle 2 -> ball
    ----------------------------------------------------------------------------
    draw : process(hcount, vcount, ball_x, ball_y, ball_out, p1_y, p2_y, score1, score2)
        variable x, y   : integer range 0 to 1023;
        variable dx, dy : integer range -64 to 63;
        variable d2     : integer range 0 to 8192;
        variable r, g, b : byte;
    begin
        x := to_integer(hcount);
        y := to_integer(vcount);

        if x < H_ACTIVE and y < V_ACTIVE then
            -- Background: green field
            r := x"00"; g := x"C0"; b := x"00";

            -- Left emblem: shield with white outline, blue fill, white star
            case shield_part(x, y, EMB1_CX, EMB_Y0) is
                when 1 =>
                    r := x"FF"; g := x"FF"; b := x"FF";          -- outline
                when 2 =>
                    if star_on(x, y, EMB1_CX, EMB_Y0 + EMB_SY) then
                        r := x"FF"; g := x"FF"; b := x"FF";      -- star
                    else
                        r := x"20"; g := x"40"; b := x"C0";      -- blue fill
                    end if;
                when others =>
                    null;                                        -- not on shield
            end case;

            -- Right emblem: shield with white outline, red fill, white chevrons
            case shield_part(x, y, EMB2_CX, EMB_Y0) is
                when 1 =>
                    r := x"FF"; g := x"FF"; b := x"FF";          -- outline
                when 2 =>
                    if chevrons_on(x, y, EMB2_CX, EMB_Y0) then
                        r := x"FF"; g := x"FF"; b := x"FF";      -- chevrons
                    else
                        r := x"C0"; g := x"10"; b := x"10";      -- red fill
                    end if;
                when others =>
                    null;
            end case;

            -- Centre line: 4 px wide, inside the field only
            if x >= MID_X0 and x < MID_X1 and y >= IN_T and y < IN_B then
                r := x"FF"; g := x"FF"; b := x"FF";
            end if;

            -- Centre circle: bounding-box check first (cheap), then
            -- distance squared dx^2 + dy^2 between 47^2 and 50^2 -> 3 px ring.
            -- (Uses squared distance so no square root is needed.)
            if x >= CIRC_X - R_OUT and x <= CIRC_X + R_OUT and
               y >= CIRC_Y - R_OUT and y <= CIRC_Y + R_OUT then
                dx := x - CIRC_X;
                dy := y - CIRC_Y;
                d2 := dx * dx + dy * dy;
                if d2 <= R_OUT * R_OUT and d2 >= R_IN * R_IN then
                    r := x"FF"; g := x"FF"; b := x"FF";
                end if;
            end if;

            -- Border: top and bottom walls (full width)
            if ((y >= OUT_T and y < IN_T) or (y >= IN_B and y < OUT_B)) and x >= OUT_L and x < OUT_R then
                r := x"FF"; g := x"FF"; b := x"FF";
            -- Left and right walls, skipping y 170..309 to leave the goal openings
            elsif ((x >= OUT_L and x < IN_L) or (x >= IN_R and x < OUT_R)) and
                  y >= OUT_T and y < OUT_B and (y < GATE_T or y >= GATE_B) then
                r := x"FF"; g := x"FF"; b := x"FF";
            end if;

            -- Scores (white seven-segment digits above the field).
            -- Tens digit is only drawn when non-zero (leading-zero blanking).
            if (score1(7 downto 4) /= 0 and digit_on(x, y, S1_TENS_X, DIG_Y, seg7(score1(7 downto 4)))) or
               digit_on(x, y, S1_ONES_X, DIG_Y, seg7(score1(3 downto 0))) or
               (score2(7 downto 4) /= 0 and digit_on(x, y, S2_TENS_X, DIG_Y, seg7(score2(7 downto 4)))) or
               digit_on(x, y, S2_ONES_X, DIG_Y, seg7(score2(3 downto 0))) then
                r := x"FF"; g := x"FF"; b := x"FF";
            end if;

            -- Paddle 1 (blue rectangle, left side)
            if x >= P1_X and x < P1_X + PAD_W and y >= p1_y and y < p1_y + PAD_H then
                r := x"00"; g := x"00"; b := x"FF";
            end if;

            -- Paddle 2 (red rectangle, right side)
            if x >= P2_X and x < P2_X + PAD_W and y >= p2_y and y < p2_y + PAD_H then
                r := x"FF"; g := x"00"; b := x"00";
            end if;

            -- Ball (drawn last, so always on top):
            -- yellow during play, red after a goal
            if x >= ball_x and x < ball_x + BALL and y >= ball_y and y < ball_y + BALL then
                if ball_out = '1' then
                    r := x"FF"; g := x"00"; b := x"00";
                else
                    r := x"FF"; g := x"FF"; b := x"00";
                end if;
            end if;
        else
            -- Outside the visible area: output black (blanking)
            r := x"00"; g := x"00"; b := x"00";
        end if;

        r_next <= r;
        g_next <= g;
        b_next <= b;
    end process;

    ----------------------------------------------------------------------------
    -- OUTPUTS (registered): sync pulses and colour.
    -- H low for hcount 656..751 (640 + 16 front porch, 96 wide).
    -- V low for vcount 490..491 (480 + 10 front porch, 2 lines).
    -- Sync and RGB are registered on the same clk25 edge so they stay aligned,
    -- and registering removes glitches from the combinational draw logic.
    ----------------------------------------------------------------------------
    outputs : process(clk25)
    begin
        if rising_edge(clk25) then
            -- Horizontal sync (active low)
            if hcount >= H_ACTIVE + H_FP and hcount < H_ACTIVE + H_FP + H_SYNC then
                H <= '0';
            else
                H <= '1';
            end if;

            -- Vertical sync (active low)
            if vcount >= V_ACTIVE + V_FP and vcount < V_ACTIVE + V_FP + V_SYNC then
                V <= '0';
            else
                V <= '1';
            end if;

            -- Pixel colour to the DAC
            Rout <= r_next;
            Gout <= g_next;
            Bout <= b_next;
        end if;
    end process;

end Behavioral;