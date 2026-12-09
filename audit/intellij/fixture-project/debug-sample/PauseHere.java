
public class PauseHere {
    public static void main(String[] args) throws Exception {
        int value = 21;
        int doubled = value * 2; // BREAK
        int adjusted = adjust(doubled);
        System.out.println(adjusted);
        Thread.sleep(30000);
    }

    static int adjust(int input) {
        return input;
    }
}
