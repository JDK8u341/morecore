/* SPDX-License-Identifier: Apache-2.0 */
/* One pixel grid for the serial console, neofetch and the SVG mark. */
#define MC_LOGO_ROWS 12
#define MC_LOGO_COLS 16
static const char logo[MC_LOGO_ROWS][MC_LOGO_COLS + 1] = {
    "...CCCCCCCCCC...",
    "..CCCCCCCCCCCC..",
    ".CC..........CC.",
    "CC..MM....MM....",
    "CC..MMM..MMM....",
    "CC..MMMMMMMM..oo",
    "CC..MM.MM.MM..oo",
    "CC..MM....MM....",
    "CC..MM....MM....",
    ".CC..........CC.",
    "..CCCCCCCCCCCC..",
    "...CCCCCCCCCC..."
};
