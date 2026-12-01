
public class PauseHere {
    public static void main(String[] args) throws Exception {
        int value = 21;
        int doubled = value * 2; // BREAK
        System.out.println(doubled);
        Thread.sleep(30000);
    }
}
