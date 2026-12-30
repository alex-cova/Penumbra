//! receiver: java.lang.String
//! contains: length
package com.acme.cases;

class ChainNewlineDot {
    void test(String text) {
        text.
            le/*|*/
    }
}
